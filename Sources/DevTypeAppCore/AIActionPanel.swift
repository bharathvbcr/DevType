import AppKit
import ExpanderEngine

/// User-facing action metadata shared by palette rendering and filtering.
///
/// Keeping this mapping outside the controller prevents the row label and the search corpus from
/// drifting apart. Descriptions are keys derived from the action's canonical title key; behavior
/// remains an explicit semantic classification because it also drives the badge tint.
enum AIActionBehavior: CaseIterable, Equatable {
    case preserves
    case shortens
    case expands
    case rewrites

    var localizationKey: String {
        switch self {
        case .preserves: return "ai.badge.preserves"
        case .shortens: return "ai.badge.shortens"
        case .expands: return "ai.badge.expands"
        case .rewrites: return "ai.badge.rewrites"
        }
    }
}

struct AIActionPresentation: Equatable {
    let kind: AITransformKind

    var descriptionKey: String { "\(kind.localizationKey).description" }

    var behavior: AIActionBehavior {
        switch kind {
        case .proofread, .translate, .translateTelugu, .translateHindi:
            return .preserves
        case .condense, .mergeRewrite, .gitCommitMessage, .removeMarkdown:
            return .shortens
        case .expand, .generateDocstring, .generateUnitTests, .explainCode, .explainRegex:
            return .expands
        case .rewrite, .paraphrase, .formal, .friendly, .bulletize, .promptEnhance,
             .toJson, .sqlQuery, .fixCode, .custom, .toMarkdown, .toTable:
            return .rewrites
        }
    }
}

/// One selectable row in `AIActionPanel`: either a built-in transform or a saved AI snippet.
enum AIActionPaletteItem: Equatable {
    case builtIn(AITransformKind)
    case savedSnippet(SnippetModel)

    var selection: AIActionSelection? {
        switch self {
        case .builtIn(let kind):
            return AIActionSelection(kind: kind)
        case .savedSnippet(let snippet):
            return AIActionSelection.forSnippet(snippet)
        }
    }
}

/// Immutable filter result so zero matches is a first-class presentation state rather than an
/// accidental empty table. `localize` is injected to make every searchable field testable.
struct AIActionPaletteProjection: Equatable {
    let items: [AIActionPaletteItem]

    var actions: [AITransformKind] {
        items.compactMap { item in
            if case .builtIn(let kind) = item { return kind }
            return nil
        }
    }

    init(
        actions candidates: [AITransformKind],
        query: String,
        localize: (String) -> String
    ) {
        self.init(
            items: candidates.map(AIActionPaletteItem.builtIn),
            query: query,
            localize: localize
        )
    }

    init(
        items candidates: [AIActionPaletteItem],
        query: String,
        localize: (String) -> String
    ) {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !needle.isEmpty else {
            items = candidates
            return
        }
        items = candidates.filter { item in
            switch item {
            case .builtIn(let kind):
                let presentation = AIActionPresentation(kind: kind)
                return TokenizedFilter.matches(query: needle, fields: [
                    localize(kind.localizationKey),
                    localize(presentation.descriptionKey),
                    localize(presentation.behavior.localizationKey)
                ])
            case .savedSnippet(let snippet):
                var fields = [
                    snippet.displayTitle,
                    snippet.triggerKeyword,
                    snippet.replacementText,
                    localize("ai.palette.savedBadge")
                ]
                fields.append(contentsOf: snippet.tags)
                return TokenizedFilter.matches(query: needle, fields: fields)
            }
        }
    }

    var showsEmptyState: Bool { items.isEmpty }
    var initialSelection: Int? { items.isEmpty ? nil : 0 }
}

/// Spotlight-style action picker for on-device AI transforms (hotkey path).
///
/// Modeled on `InlineSearchPanel`: suspend matching on open, resume on close,
/// capture `sourceApp` for reactivation after a pick.
enum AIActionPanel {
    static let baseMinimumContentSize = NSSize(width: 460, height: 520)
    static let preferredSizeDefaultsKey = "devtype.aiActionPanel.preferredContentSize"
    static var sizeDefaultsForTesting: UserDefaults?

    private static var panel: FormKeyablePanel?
    private static var controller: AIActionController?
    private static var activeSessionID: UUID?
    private static var pendingOnCancel: (() -> Void)?

    static var isOpen: Bool { panel?.isVisible == true }
    static var activePaletteItemsForTesting: [AIActionPaletteItem] { controller?.allItemsForTesting ?? [] }

    /// - Parameter modelUnavailable: why the on-device model cannot be used, when it
    ///   cannot. The panel then lists only the actions that do not need it and says so,
    ///   instead of offering twenty rows that would all fail.
    static func present(
        input: String,
        source: SelectionReader.Source,
        sourceApp: NSRunningApplication? = nil,
        sourceAppBundleID: String? = nil,
        routeLocality: AIDataLocality? = nil,
        loc: LocalizationManager = .shared,
        modelUnavailable: AIModelAvailability.Reason? = nil,
        savedCommands: [SnippetModel]? = nil,
        intentContext: AppIntentContext = .neutral,
        actionOrderOverride: [AITransformKind]? = nil,
        onSaveCustomPrompt: ((String) -> Void)? = nil,
        aboveWindow: NSWindow? = nil,
        onPick: @escaping (AIActionSelection, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)? = nil,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)? = nil
    ) {
        if isOpen { close() }
        let modelAvailable = modelUnavailable == nil
        let resolvedSavedCommands: [SnippetModel]
        if let savedCommands {
            resolvedSavedCommands = AICommandRegistry.savedCommands(
                from: savedCommands,
                modelAvailable: modelAvailable
            )
        } else {
            resolvedSavedCommands = AICommandRegistry.savedCommands(
                in: SnippetStore.shared.loadGroups(),
                modelAvailable: modelAvailable
            )
        }
        let resolvedSourceBundleID = sourceAppBundleID ?? sourceApp?.bundleIdentifier
        let resolvedLocality = routeLocality
            ?? (modelUnavailable != nil
                ? .onDevice
                : AITransformRouter.shared.resolvedDataLocality(appBundleID: resolvedSourceBundleID))
        open(
            input: input,
            source: source,
            sourceApp: sourceApp,
            routeLocality: resolvedLocality,
            loc: loc,
            modelUnavailable: modelUnavailable,
            savedCommands: resolvedSavedCommands,
            intentContext: intentContext,
            actionOrderOverride: actionOrderOverride,
            onSaveCustomPrompt: onSaveCustomPrompt,
            aboveWindow: aboveWindow,
            onPick: onPick,
            onCancel: onCancel,
            onAnnouncement: onAnnouncement
        )
    }

    static func close(resumeMatching: Bool = true) {
        let sessionID = activeSessionID
        clearLocalState()
        InteractiveOverlayCoordinator.shared.dismiss(
            sessionID: sessionID,
            kind: .aiAction,
            resumeMatching: resumeMatching
        )
    }

    private static func clearLocalState() {
        pendingOnCancel = nil
        activeSessionID = nil
        panel = nil
        controller = nil
    }

    private static func open(
        input: String,
        source: SelectionReader.Source,
        sourceApp: NSRunningApplication?,
        routeLocality: AIDataLocality,
        loc: LocalizationManager,
        modelUnavailable: AIModelAvailability.Reason?,
        savedCommands: [SnippetModel],
        intentContext: AppIntentContext,
        actionOrderOverride: [AITransformKind]?,
        onSaveCustomPrompt: ((String) -> Void)?,
        aboveWindow: NSWindow?,
        onPick: @escaping (AIActionSelection, NSRunningApplication?) -> Void,
        onCancel: (() -> Void)?,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?
    ) {
        pendingOnCancel = onCancel

        // No point warming a session for a panel that is about to offer only local work.
        if modelUnavailable == nil {
            Task {
                await AITransformRouter.shared.prewarm(
                    kind: .proofread,
                    customInstructions: nil,
                    intentContext: intentContext
                )
            }
        }

        let resolvedOrderOverride = actionOrderOverride
            ?? intentContext.bundleID.flatMap { AppRuleStore.shared.aiActionOrderOverride(for: $0) }

        let panelTitle = loc.s("ai.palette.title")
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(origin: .zero, size: baseMinimumContentSize),
            keyboardPolicy: .aiActionPalette,
            title: panelTitle,
            accessibilityLabel: panelTitle,
            aboveWindow: aboveWindow,
            isResizable: true
        )

        var presentedSessionID: UUID?
        var capturedSourceApp: NSRunningApplication?
        let controller = AIActionController(
            input: input,
            source: source,
            routeLocality: routeLocality,
            loc: loc,
            modelUnavailable: modelUnavailable,
            savedCommands: savedCommands,
            intentContext: intentContext,
            actionOrderOverride: resolvedOrderOverride,
            onSaveCustomPrompt: onSaveCustomPrompt,
            onPick: { selection in
                let sourceApp = capturedSourceApp
                close(resumeMatching: true)
                onPick(selection, sourceApp)
            },
            onCancel: {
                let cancelCallback = pendingOnCancel
                let sessionID = presentedSessionID ?? activeSessionID
                clearLocalState()
                InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                    sessionID: sessionID,
                    kind: .aiAction,
                    mode: .cancel
                )
                cancelCallback?()
            },
            onAnnouncement: onAnnouncement
        )
        panel.contentView = controller.view
        panel.dtBindResizableMinimumContentSize(
            baseMinimumContentSize,
            defaults: sizeDefaultsForTesting ?? .standard,
            persistenceKey: preferredSizeDefaultsKey
        )
        panel.submitHandler = { [weak controller] in
            controller?.confirmReturn()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        panel.shortcutHandler = { [weak controller] shortcut, _ in
            controller?.handleKeyboardShortcut(shortcut) ?? false
        }
        panel.moveSelectionHandler = { [weak controller] delta in
            controller?.handleKeyboardMove(delta) ?? false
        }
        panel.isEditingTextFieldHandler = { [weak controller] in
            controller?.isEditingAnyTextField ?? false
        }
        controller.rebuildKeyViewLoop(in: panel)
        FloatingPanelChrome.positionNearTop(panel)

        self.panel = panel
        self.controller = controller
        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .aiAction,
            panel: panel,
            aboveWindow: aboveWindow,
            sourceApp: sourceApp,
            afterOrder: {
                controller.focusSearch()
                FloatingPanelChrome.animateIn(panel)
            },
            onOutsideDismiss: {
                dismissFromOutsideInteraction()
            },
            onSuperseded: {
                clearLocalState()
            },
            onWindowClosed: {
                clearLocalState()
            }
        )
        presentedSessionID = session.id
        capturedSourceApp = session.sourceApp
        if self.panel === panel {
            activeSessionID = session.id
        }
    }

    private static func dismissFromOutsideInteraction() {
        guard panel != nil else { return }
        let cancelCallback = pendingOnCancel
        close()
        cancelCallback?()
    }
}

// MARK: - Controller

private final class AIActionController: NSViewController, NSTableViewDataSource, NSTableViewDelegate, NSSearchFieldDelegate, NSTextFieldDelegate {
    private let inputPreview: String
    private let rawInput: String
    private let source: SelectionReader.Source
    private let routeLocality: AIDataLocality
    private let loc: LocalizationManager
    private let onPick: (AIActionSelection) -> Void
    private let onCancel: () -> Void
    private let onSaveCustomPrompt: ((String) -> Void)?
    private let onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)?
    private let modelUnavailable: AIModelAvailability.Reason?
    private let allItems: [AIActionPaletteItem]
    var allItemsForTesting: [AIActionPaletteItem] { allItems }
    private var filteredItems: [AIActionPaletteItem] = []
    private var selection = 0
    private var hasLoadedInitialProjection = false
    private lazy var accessibilityCoordinator = FloatingPanelAccessibilityCoordinator(
        keyViewLoopCoordinator: KeyViewLoopCoordinator(),
        announcementCoordinator: VoiceOverAnnouncementCoordinator(
            post: { [weak self] message, priority, allowDuringVoiceCapture in
                self?.onAnnouncement?(message, priority)
                DevTypeAccessibility.announce(
                    message,
                    priority: priority,
                    allowDuringVoiceCapture: allowDuringVoiceCapture
                )
            }
        )
    )

    private let searchField = DevTypeTheme.makeSearchField()
    private let customField = ThemedTextField(style: .footnote, minimumHeight: 24)
    private let routeBadgePill = PillBadgeView(text: "", tint: DevTypeTheme.accent, showsDot: true)
    private var saveCommandButton: NSButton?
    private let tableView = NSTableView()
    private var scrollView = NSScrollView()
    private let emptyState = NSView()
    private var saveSelectionButton: NSButton?

    init(
        input: String,
        source: SelectionReader.Source,
        routeLocality: AIDataLocality,
        loc: LocalizationManager,
        modelUnavailable: AIModelAvailability.Reason?,
        savedCommands: [SnippetModel],
        intentContext: AppIntentContext = .neutral,
        actionOrderOverride: [AITransformKind]? = nil,
        onSaveCustomPrompt: ((String) -> Void)?,
        onPick: @escaping (AIActionSelection) -> Void,
        onCancel: @escaping () -> Void,
        onAnnouncement: ((String, NSAccessibilityPriorityLevel) -> Void)? = nil
    ) {
        self.modelUnavailable = modelUnavailable
        let savedItems = savedCommands.map(AIActionPaletteItem.savedSnippet)
        let builtInItems = AITransformKind.palette(
            modelAvailable: modelUnavailable == nil,
            intentProfile: intentContext.profile,
            orderOverride: actionOrderOverride
        )
        .map(AIActionPaletteItem.builtIn)
        self.allItems = savedItems + builtInItems
        self.rawInput = input
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let preview = trimmed
            .replacingOccurrences(of: "\n", with: " ")
        self.inputPreview = preview.count > 120
            ? String(preview.prefix(117)) + "…"
            : preview
        self.source = source
        self.routeLocality = routeLocality
        self.loc = loc
        self.onSaveCustomPrompt = onSaveCustomPrompt
        self.onPick = onPick
        self.onCancel = onCancel
        self.onAnnouncement = onAnnouncement
        self.filteredItems = allItems
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// Save the text this panel already holds. `close` drops the panel without
    /// activating the source app, which would cover the editor that is about to open.
    @objc private func saveSelectionAsSnippet() {
        let text = rawInput
        AIActionPanel.close(resumeMatching: true)
        let draft = SnippetManagerViewController.SelectionSnippetDraft.make(fromCapturedText: text)
        (NSApp.delegate as? AppDelegate)?.presentNewSnippet(draft: draft)
    }

    /// Save the one-shot custom prompt typed in `customField` as a reusable custom AI snippet.
    @objc private func saveCustomPromptAsSnippet() {
        guard modelUnavailable == nil,
              let prompt = AIActionSelection.normalized(customField.stringValue) else {
            return
        }
        AIActionPanel.close(resumeMatching: true)
        if let onSaveCustomPrompt {
            onSaveCustomPrompt(prompt)
            return
        }
        let draft = SnippetModel(
            title: SnippetEditorSheet.derivedTitle(from: prompt, localization: loc),
            triggerKeyword: "",
            replacementText: prompt,
            isCaseSensitive: false,
            aiTransform: AITransformKind.custom.rawValue,
            isSecret: false
        )
        (NSApp.delegate as? AppDelegate)?.presentNewSnippet(draft: draft)
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.10),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: AIActionPanel.baseMinimumContentSize)
        let root = glass.contentView

        let badge = IconBadgeView(symbol: "sparkles", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("ai.palette.title"),
            style: .subheadline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        // A short list needs a reason, or it reads as actions having gone missing. The
        // subtitle already sits under the title and says what the panel is for; when the
        // model is out, saying why is more useful than saying that again.
        let subtitleText: String
        if let reason = modelUnavailable {
            subtitleText = AITransformFlow.localizedAvailability(reason, loc: loc)
        } else {
            subtitleText = loc.s(source == .clipboard ? "ai.palette.clipboardSubtitle" : "ai.palette.subtitle")
        }
        let subtitleLabel = DevTypeTheme.makeLabel(
            subtitleText,
            style: .micro,
            color: modelUnavailable == nil ? DevTypeTheme.textTertiary : DevTypeTheme.statusOrange
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        if modelUnavailable != nil {
            subtitleLabel.toolTip = subtitleText
        }

        let routeText = routeLocality == .cloud
            ? loc.s("ai.route.cloud")
            : loc.s("ai.route.local")
        let routeTint = routeLocality == .cloud
            ? DevTypeTheme.statusOrange
            : DevTypeTheme.accent
        routeBadgePill.update(text: routeText, tint: routeTint)
        routeBadgePill.translatesAutoresizingMaskIntoConstraints = false
        routeBadgePill.setAccessibilityLabel(routeText)

        let titleRow = NSStackView(views: [titleLabel, routeBadgePill])
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 6
        titleRow.translatesAutoresizingMaskIntoConstraints = false

        let headerText = NSStackView(views: [titleRow, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let escCap = KeyCapView("esc")
        root.addSubview(badge)
        root.addSubview(headerText)
        root.addSubview(escCap)

        // Preview box
        let previewBox = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            border: { NSColor.separatorColor },
            borderWidth: 1,
            cornerRadius: 6
        )
        previewBox.translatesAutoresizingMaskIntoConstraints = false

        let previewText: String
        if inputPreview.isEmpty {
            previewText = loc.s(source == .clipboard ? "ai.palette.clipboardPreview" : "ai.palette.selectionPreview")
        } else if source == .clipboard {
            previewText = "\(loc.s("ai.palette.clipboardPreview")): \(inputPreview)"
        } else {
            previewText = inputPreview
        }
        let previewLabel = DevTypeTheme.makeLabel(
            previewText,
            style: .caption2,
            color: DevTypeTheme.textSecondary
        )
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewBox.addSubview(previewLabel)
        root.addSubview(previewBox)

        // Search Field
        searchField.placeholderString = loc.s("ai.panel.searchPlaceholder")
        searchField.setAccessibilityLabel(loc.s("ai.panel.searchLabel"))
        if let reason = modelUnavailable {
            searchField.setAccessibilityHelp(AITransformFlow.localizedAvailability(reason, loc: loc))
        }
        searchField.dtBindFont(style: .footnote)
        searchField.focusRingType = .default
        searchField.delegate = self
        searchField.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(searchField)

        let divider = DevTypeTheme.makeHairline()
        root.addSubview(divider)

        scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 44)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.doubleAction = #selector(confirmSelection)
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row")))
        tableView.setAccessibilityLabel(loc.s("ai.palette.title"))
        scrollView.documentView = tableView
        root.addSubview(scrollView)
        setupEmptyState(in: root)

        // Custom Instruction Field + Save Command action
        customField.placeholderString = modelUnavailable == nil
            ? loc.s("ai.panel.customPrompt")
            : loc.s("ai.palette.customUnavailable")
        customField.setAccessibilityLabel(loc.s("ai.panel.customPromptLabel"))
        if let reason = modelUnavailable {
            customField.setAccessibilityHelp(
                "\(loc.s("ai.palette.customUnavailable")). \(AITransformFlow.localizedAvailability(reason, loc: loc))"
            )
        } else {
            customField.setAccessibilityHelp(loc.s("ai.palette.hint.pick"))
        }
        customField.isEnabled = modelUnavailable == nil
        customField.focusRingType = .default
        customField.delegate = self
        customField.translatesAutoresizingMaskIntoConstraints = false

        let saveCmdButton = DevTypeTheme.makeButton(
            title: loc.s("ai.palette.saveCommand"),
            target: self,
            action: #selector(saveCustomPromptAsSnippet),
            style: .footnote,
            weight: .medium
        )
        saveCmdButton.bezelStyle = .rounded
        saveCmdButton.controlSize = .small
        saveCmdButton.keyEquivalent = ""
        saveCmdButton.isEnabled = false
        saveCmdButton.isHidden = modelUnavailable != nil
        saveCmdButton.setContentHuggingPriority(.required, for: .horizontal)
        saveCmdButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        saveCmdButton.translatesAutoresizingMaskIntoConstraints = false
        saveCommandButton = saveCmdButton

        let customRow = NSStackView(views: [customField, saveCmdButton])
        customRow.orientation = .horizontal
        customRow.alignment = .centerY
        customRow.spacing = 6
        customRow.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(customRow)

        let footerDivider = DevTypeTheme.makeHairline()
        root.addSubview(footerDivider)

        // A clipboard fallback is not the user's selection. Blank text has nothing to save.
        // Closing the panel must not activate the source app: that would hide the editor.
        let showSaveSelection = source != .clipboard && !SelectionReader.isBlankSelection(rawInput)
        let saveSelectionButton = DevTypeTheme.makeButton(
            title: loc.s("ai.palette.saveSelection"),
            target: self,
            action: #selector(saveSelectionAsSnippet),
            style: .footnote,
            weight: .medium
        )
        saveSelectionButton.bezelStyle = .rounded
        saveSelectionButton.controlSize = .small
        saveSelectionButton.keyEquivalent = ""
        saveSelectionButton.translatesAutoresizingMaskIntoConstraints = false
        saveSelectionButton.isHidden = !showSaveSelection
        if showSaveSelection {
            self.saveSelectionButton = saveSelectionButton
            root.addSubview(saveSelectionButton)
        } else {
            self.saveSelectionButton = nil
        }

        let quickCap = KeyCapView("⌘1–9")
        let quickLabel = DevTypeTheme.makeLabel(
            loc.s("ai.palette.quick"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        quickLabel.lineBreakMode = .byTruncatingTail
        quickLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let navigateCap = KeyCapView("↑↓")
        let navigateLabel = DevTypeTheme.makeLabel(
            loc.s("search.hint.navigate"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        navigateLabel.lineBreakMode = .byTruncatingTail
        navigateLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let pickCap = KeyCapView("↩")
        let pickLabel = DevTypeTheme.makeLabel(
            loc.s("search.hint.expand"),
            style: .micro, weight: .medium,
            color: DevTypeTheme.textTertiary
        )
        pickLabel.lineBreakMode = .byTruncatingTail
        pickLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let footerRow = AdaptiveFlowRow(
            views: [
                makeFooterHint(cap: quickCap, label: quickLabel),
                makeFooterHint(cap: navigateCap, label: navigateLabel),
                makeFooterHint(cap: pickCap, label: pickLabel)
            ],
            horizontalSpacing: 12,
            rowSpacing: 4
        )
        footerRow.identifier = NSUserInterfaceItemIdentifier("ai.palette.footerRow")
        root.addSubview(footerRow)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerText.trailingAnchor.constraint(lessThanOrEqualTo: escCap.leadingAnchor, constant: -10),
            escCap.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            escCap.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            previewBox.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 10),
            previewBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            previewBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            previewBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 28),

            previewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 8),
            previewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -8),
            previewLabel.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 6),
            previewLabel.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -6),

            searchField.topAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: 8),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            searchField.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),

            divider.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 8),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: customRow.topAnchor, constant: -6),

            customRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            customRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            customRow.bottomAnchor.constraint(
                equalTo: showSaveSelection ? saveSelectionButton.topAnchor : footerDivider.topAnchor,
                constant: -6
            ),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            footerDivider.bottomAnchor.constraint(equalTo: footerRow.topAnchor, constant: -8),

            footerRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footerRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            footerRow.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10)
        ])
        if showSaveSelection {
            NSLayoutConstraint.activate([
                saveSelectionButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                saveSelectionButton.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -16),
                saveSelectionButton.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -6)
            ])
        }

        view = glass
    }

    private func makeFooterHint(cap: KeyCapView, label: NSTextField) -> NSStackView {
        let stack = NSStackView(views: [cap, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.setContentHuggingPriority(.required, for: .horizontal)
        stack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return stack
    }

    private func setupEmptyState(in root: NSView) {
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.symbol(
            "text.magnifyingglass",
            size: 26,
            weight: .light,
            color: DevTypeTheme.accent.withAlphaComponent(0.7)
        )
        icon.imageScaling = .scaleProportionallyUpOrDown
        icon.dtSetAccessibilityElement(false)

        let title = DevTypeTheme.makeLabel(
            loc.s("ai.palette.empty"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        let subtitle = DevTypeTheme.makeLabel(
            loc.s("ai.palette.emptyHint"),
            style: .caption2,
            color: DevTypeTheme.textTertiary
        )
        subtitle.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView(views: [icon, title, subtitle])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addSubview(stack)
        let emptyTitle = loc.s("ai.palette.empty")
        let emptyHint = loc.s("ai.palette.emptyHint")
        emptyState.dtHideSubviewsFromAccessibility()
        emptyState.dtApplyAccessibility(
            role: .group,
            label: emptyHint.isEmpty ? emptyTitle : "\(emptyTitle). \(emptyHint)",
            help: emptyHint
        )
        root.addSubview(emptyState)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyState.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyState.centerYAnchor),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        hasLoadedInitialProjection = false
        applyProjection(AIActionPaletteProjection(
            items: allItems,
            query: searchField.stringValue,
            localize: { loc.s($0) }
        ))
        hasLoadedInitialProjection = true
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        accessibilityCoordinator.resetAnnouncements(clearHistory: true)
    }

    func focusSearch() {
        view.window?.makeFirstResponder(searchField)
    }

    func focusTable() {
        view.window?.makeFirstResponder(tableView)
    }

    @discardableResult
    func rebuildKeyViewLoop(in panel: FormKeyablePanel? = nil) -> [NSView] {
        let targetPanel = panel ?? (isViewLoaded ? view.window as? FormKeyablePanel : nil)
        accessibilityCoordinator.updateTitle(loc.s("ai.palette.title"), on: targetPanel)
        let tableSection: [NSView] = filteredItems.isEmpty ? [] : [tableView]
        let customSection: [NSView] = [customField, saveCommandButton].compactMap { $0 }
        let footerSection: [NSView] = [saveSelectionButton].compactMap { $0 }
        return accessibilityCoordinator.updateKeyViewLoop(
            sections: [
                [searchField],
                tableSection,
                customSection,
                footerSection
            ],
            in: targetPanel,
            preferredInitialFirstResponder: searchField,
            allowAsyncFocusHandoff: false
        )
    }

    /// Whether the instruction field is taking keystrokes.
    ///
    /// A focused `NSTextField` is *not* the window's first responder — its field editor
    /// (an `NSTextView`) is, so identity-comparing the responder against the control never
    /// matched. That silent mismatch is why ⏎ in this field ran the highlighted row instead
    /// of the instruction typed into it. `currentEditor()` answers the question the
    /// responder comparison was trying to ask.
    private var isEditingInstructionField: Bool {
        customField.currentEditor() != nil
    }

    /// Whether either the search field or custom instruction field currently has an active
    /// field editor, used to suppress bare `1`–`9` quick-picks while typing.
    var isEditingAnyTextField: Bool {
        searchField.currentEditor() != nil || customField.currentEditor() != nil
    }

    func cancelFromKeyboard() {
        onCancel()
    }

    func handleKeyboardShortcut(_ shortcut: ModalSheetShortcut) -> Bool {
        guard case .quickPick(let idx) = shortcut,
              filteredItems.indices.contains(idx),
              let picked = filteredItems[idx].selection else {
            return false
        }
        onPick(picked)
        return true
    }

    func handleKeyboardMove(_ delta: Int) -> Bool {
        guard !filteredItems.isEmpty else { return false }
        moveSelection(delta)
        return true
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        ModalSheetKeyboardPolicy.aiActionPalette.dispatchPaletteCommand(
            commandSelector,
            in: textView,
            actions: ModalSheetPaletteActions(
                moveSelection: { [weak self] delta in
                    self?.moveSelection(delta)
                },
                commit: { [weak self] in
                    self?.confirmReturn()
                },
                cancel: { [weak self] in
                    self?.onCancel()
                }
            )
        )
    }

    func controlTextDidChange(_ obj: Notification) {
        if (obj.object as? NSSearchField) === searchField {
            applyProjection(AIActionPaletteProjection(
                items: allItems,
                query: searchField.stringValue,
                localize: { loc.s($0) }
            ))
        } else if (obj.object as? NSTextField) === customField {
            let wasEnabled = saveCommandButton?.isEnabled ?? false
            let isEnabled = modelUnavailable == nil
                && AIActionSelection.normalized(customField.stringValue) != nil
            saveCommandButton?.isEnabled = isEnabled
            if wasEnabled != isEnabled {
                rebuildKeyViewLoop()
            }
        }
    }

    private func applyProjection(_ projection: AIActionPaletteProjection) {
        filteredItems = projection.items
        selection = projection.initialSelection ?? -1
        tableView.reloadData()
        emptyState.isHidden = !projection.showsEmptyState
        if let selected = projection.initialSelection {
            tableView.selectRowIndexes(IndexSet(integer: selected), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        rebuildKeyViewLoop()
        if hasLoadedInitialProjection {
            if projection.showsEmptyState {
                let title = loc.s("ai.palette.empty")
                let subtitle = loc.s("ai.palette.emptyHint")
                let emptyAnnouncement = subtitle.isEmpty ? title : "\(title). \(subtitle)"
                accessibilityCoordinator.announceCoalesced(emptyAnnouncement)
            } else {
                accessibilityCoordinator.announceCoalesced(
                    VoiceOverAnnouncementCoordinator.resultsCountMessage(projection.items.count, localization: loc)
                )
            }
        }
    }

    private func moveSelection(_ delta: Int) {
        guard !filteredItems.isEmpty else { return }
        let nextSelection = min(max(0, selection + delta), filteredItems.count - 1)
        let selectionChanged = nextSelection != selection || tableView.selectedRow != nextSelection
        selection = nextSelection
        tableView.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
        tableView.scrollRowToVisible(selection)
        guard selectionChanged else { return }
        postSelectionAccessibilityNotifications(forRow: selection)
    }

    private func postSelectionAccessibilityNotifications(forRow row: Int) {
        guard filteredItems.indices.contains(row) else { return }
        DevTypeAccessibility.postNotification(.selectedRowsChanged, for: tableView)
        if let rowElement = tableView.view(atColumn: 0, row: row, makeIfNecessary: true)
            ?? tableView.rowView(atRow: row, makeIfNecessary: true) {
            DevTypeAccessibility.postNotification(.focusedUIElementChanged, for: rowElement)
        }
    }

    /// ⏎: the instruction field wins while it is being edited, otherwise the highlighted row.
    /// `AIActionSelection` owns that decision so the typed text and `.custom` travel together —
    /// `.custom` on its own is a wrapper prompt with no direction in it.
    func confirmReturn() {
        guard let selection = AIActionSelection.confirmingReturn(
            instructionFieldText: customField.stringValue,
            // `.custom` is a model transform, so with no model there is no custom pick to
            // make. The field is disabled in that state too; this does not lean on a
            // disabled NSTextField refusing to open a field editor.
            isEditingInstructionField: isEditingInstructionField && modelUnavailable == nil,
            highlightedSelection: highlightedSelection
        ) else { return }
        onPick(selection)
    }

    /// Double-click: always the row under the cursor, never the instruction field.
    @objc private func confirmSelection() {
        guard let picked = highlightedSelection else { return }
        onPick(picked)
    }

    private var highlightedSelection: AIActionSelection? {
        filteredItems.indices.contains(selection) ? filteredItems[selection].selection : nil
    }

    func numberOfRows(in tableView: NSTableView) -> Int { filteredItems.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard filteredItems.indices.contains(row) else { return nil }
        let item = filteredItems[row]
        let identifier = NSUserInterfaceItemIdentifier("aiActionCell")
        let cell: AIActionRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? AIActionRowView {
            cell = reused
        } else {
            cell = AIActionRowView()
            cell.identifier = identifier
        }

        let numStr = row < 9 ? "⌘\(row + 1)" : nil
        switch item {
        case .builtIn(let kind):
            let presentation = AIActionPresentation(kind: kind)
            cell.configure(
                shortcut: numStr,
                title: loc.s(kind.localizationKey),
                detail: loc.s(presentation.descriptionKey),
                tag: loc.s(presentation.behavior.localizationKey),
                tagTint: behaviorTint(for: presentation.behavior),
                loc: loc
            )
        case .savedSnippet(let snippet):
            let kind = AITransformKind.named(snippet.aiTransform) ?? .custom
            let detail: String
            if kind == .custom {
                let singleLine = snippet.replacementText
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: "\n", with: " ")
                detail = singleLine.count > 80
                    ? String(singleLine.prefix(77)) + "…"
                    : singleLine
            } else {
                detail = loc.s(kind.localizationKey)
            }
            cell.configure(
                shortcut: numStr,
                title: snippet.displayTitle,
                detail: detail,
                tag: loc.s("ai.palette.savedBadge"),
                tagTint: DevTypeTheme.accent,
                loc: loc
            )
        }
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        if tableView.selectedRow >= 0 {
            selection = tableView.selectedRow
        }
    }

    private func behaviorTint(for behavior: AIActionBehavior) -> NSColor {
        switch behavior {
        case .preserves:
            return DevTypeTheme.statusGreen
        case .shortens:
            return DevTypeTheme.statusOrange
        case .expands:
            return DevTypeTheme.statusBlue
        case .rewrites:
            return DevTypeTheme.accent
        }
    }
}

// MARK: - Row View

private final class AIActionRowView: NSTableCellView {
    private let shortcutCap = KeyCapView("⌘1")
    private let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let detailLabel = DevTypeTheme.makeLabel("", style: .micro, color: DevTypeTheme.textSecondary)
    private let tagPill = PillBadgeView(text: "", tint: DevTypeTheme.accent)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setup()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setup()
    }

    private func setup() {
        shortcutCap.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        tagPill.translatesAutoresizingMaskIntoConstraints = false

        let textStack = NSStackView(views: [titleLabel, detailLabel])
        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false

        addSubview(shortcutCap)
        addSubview(textStack)
        addSubview(tagPill)

        NSLayoutConstraint.activate([
            shortcutCap.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            shortcutCap.centerYAnchor.constraint(equalTo: centerYAnchor),

            textStack.leadingAnchor.constraint(equalTo: shortcutCap.trailingAnchor, constant: 8),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor),
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: tagPill.leadingAnchor, constant: -8),

            tagPill.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            tagPill.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    func configure(
        shortcut: String?,
        title: String,
        detail: String,
        tag: String,
        tagTint: NSColor,
        loc: LocalizationManager
    ) {
        if let shortcut {
            shortcutCap.isHidden = false
            shortcutCap.text = shortcut
        } else {
            shortcutCap.isHidden = true
        }
        titleLabel.stringValue = title
        detailLabel.stringValue = detail
        tagPill.update(text: tag, tint: tagTint)

        dtHideSubviewsFromAccessibility()
        dtApplyAccessibility(
            role: NSAccessibility.Role.row,
            label: loc.s("ai.palette.row.axLabel", title, tag),
            value: detail,
            help: shortcut.map { loc.s("ai.palette.row.axHelp", $0) }
                ?? loc.s("ai.palette.row.axHelpNoShortcut")
        )
    }
}
