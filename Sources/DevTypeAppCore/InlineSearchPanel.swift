import AppKit
import ExpanderEngine

/// Spotlight-style glass palette for snippets, AI tools, and instant commands (⌥/ by default).
enum InlineSearchPanel {
    // §8.7 — why opening the palette could abort the app, and why the fix is a `@catch`.
    //
    // Typing in the search field makes AppKit spin up two *out-of-process* text-input
    // helpers and parent their `NSRemoteView`s onto this panel. Measured by walking the
    // window tree after four keystrokes:
    //
    //     com.apple.SafariPlatformSupport.Helper  SPCompletionListServiceViewController
    //     com.apple.TextInputUI.xpc.CursorUIViewService  TUICursorUIViewService
    //
    // Each registers for `_NSWindowWillBecomeVisible`, so every subsequent window
    // ordering calls out to them via `-[NSRemoteView containingWindowWillOrderOnScreen:]`
    // — the exact frame both crash reports abort in. `TUICursorUIViewService` is still
    // reachable after the palette closes (3/3 runs), so the observer outlives the panel
    // that provoked it and is waiting for the *next* open.
    //
    // Disabling the field editor's text traits looks like the tidy fix and is not one:
    // with `isAutomaticTextCompletionEnabled = false` and `inlinePredictionType = .no`,
    // both helpers were still created (measured, unchanged). These are the system's
    // views on the system's schedule — we cannot decline them or unregister them.
    //
    // So the fix is not to avoid the callout but to survive it: see the
    // `DTMakeKeyAndOrderFrontCatchingException` call in `open`.

    /// What committing a row does.
    ///
    /// `copy` exists because the palette's *shortcut* cannot fire inside a password field —
    /// Secure Input withholds the keystroke from hotkey registration — so this mode is reached
    /// from the menu bar with the mouse, and the picked value goes to the clipboard for the
    /// user's own ⌘V rather than being injected.
    enum Mode {
        case insert
        case copy
        /// Copy mode narrowed to secrets. A flat submenu stops being usable somewhere around a
        /// dozen entries, and this is the surface where typing is available again: by the time
        /// the panel is up, DevType is frontmost, so the keystrokes are ordinary delivery to our
        /// own window rather than anything Secure Input withholds.
        case copySecrets

        var placeholderKey: String {
            switch self {
            case .insert: return "search.placeholder"
            case .copy: return "menu.copySnippet"
            case .copySecrets: return "menu.searchSecrets.placeholder"
            }
        }

        var titleKey: String {
            switch self {
            case .insert: return "search.panel.title"
            case .copy: return "search.panel.title.copy"
            case .copySecrets: return "search.panel.title.copySecrets"
            }
        }

        /// Palette commands (date tools, AI, navigation) are noise when the question is "which
        /// secret", and none of them can produce one.
        var showsCommands: Bool { self != .copySecrets }

        var showsOnlySecrets: Bool { self == .copySecrets }

        var copiesSelection: Bool { self != .insert }
    }

    /// Resolves the effective palette mode for a given source-app unavailability state.
    ///
    /// When DevType itself is frontmost (`.ownProcess`), cross-app insertion would always be
    /// refused by `SourceAppDelivery`. Routing `.insert` to `.copy` lets snippets and
    /// text-producing commands copy cleanly to the clipboard instead of recording a false
    /// Inject Issue refusal. `.copy` and `.copySecrets` are preserved unchanged.
    static func resolvedMode(
        requested: Mode,
        sourceUnavailability: SelectionReader.SourceUnavailability?,
        isMuted: Bool = false
    ) -> Mode {
        switch (requested, sourceUnavailability) {
        case (.insert, .ownProcess):
            return .copy
        case (.insert, _) where isMuted:
            return .copy
        default:
            return requested
        }
    }

    static func resolvedMode(
        requested: Mode,
        sourceApp: NSRunningApplication?,
        muteStore: AppMuteStore = .shared
    ) -> Mode {
        let isMuted = muteStore.isMutedInCurrentContext(sourceApp?.bundleIdentifier)
        return resolvedMode(
            requested: requested,
            sourceUnavailability: SourceAppDelivery.entryUnavailability(sourceApp: sourceApp),
            isMuted: isMuted
        )
    }

    /// Captures the active app/window/URL scope context from `EventTapEngine`'s cached
    /// `FrontmostContext` without making blocking AX or Apple Events calls.
    static func capturedScopeContext(
        sourceApp: NSRunningApplication?,
        frontmostContext: EventTapEngine.FrontmostContext = EventTapEngine.shared.externalFrontmostContext
    ) -> ScopeMatchContext? {
        let bundleID = sourceApp?.bundleIdentifier ?? frontmostContext.bundleID
        guard let bundleID, !bundleID.isEmpty else { return nil }
        let matchesCachedFrontmost = frontmostContext.bundleID?.caseInsensitiveCompare(bundleID) == .orderedSame
        return ScopeMatchContext(
            bundleID: bundleID,
            windowTitle: matchesCachedFrontmost ? frontmostContext.sourceContext.windowTitle : nil,
            browserURL: matchesCachedFrontmost ? frontmostContext.browserURL : nil,
            allowPendingURLVerification: false
        )
    }

    /// How a palette command pick should be handled when the palette is operating in copy mode.
    enum CopyCommandDispatch: Equatable {
        case copyText(String)
        case navigate(PaletteNavigateAction)
        case openTranscriptionStudio
        case togglePauseSpeaking
        case stopSpeaking
        case ignore
    }

    static func copyCommandDispatch(
        for command: PaletteCommand,
        insertText: String
    ) -> CopyCommandDispatch {
        guard command.action.isAvailableInCopyMode else {
            return .ignore
        }
        switch command.action {
        case .date, .clipboard, .generate, .insert:
            return insertText.isEmpty ? .ignore : .copyText(insertText)
        case .navigate(let target):
            return .navigate(target)
        case .openTranscriptionStudio:
            return .openTranscriptionStudio
        case .togglePauseSpeaking:
            return .togglePauseSpeaking
        case .stopSpeaking:
            return .stopSpeaking
        case .ai, .aiCustom, .textOp, .count, .undoAI, .voiceDictation, .speakSelection:
            return .ignore
        }
    }

    /// Secondary and primary actions available for a selected snippet row in the palette.
    enum SnippetAction: Equatable {
        case expand
        case copy
        case readAloud
        case togglePin
        case edit
        case duplicate
        case delete
    }

    /// Valid actions for `snippet` in `mode`.
    ///
    /// Secret snippets never expose edit, duplicate, delete, or read-aloud from the palette so
    /// `SecretManagerViewController` safeguards, keychain delete confirmations, and speech
    /// secret refusal invariants stay intact.
    static func availableActions(
        for snippet: SnippetModel,
        mode: Mode,
        isOutOfScope: Bool = false,
        isSpeechEnabled: Bool = VoicePreferences.isSpeechSynthesisEnabled
    ) -> [SnippetAction] {
        let copyOnly = mode.copiesSelection || isOutOfScope
        if snippet.isSecret {
            return copyOnly ? [.copy] : [.expand, .copy]
        }
        let canReadAloud = isSpeechEnabled
            && !snippet.isImageSnippet
            && !snippet.isAITransformSnippet
        if copyOnly {
            var actions: [SnippetAction] = [.copy]
            if canReadAloud {
                actions.append(.readAloud)
            }
            actions.append(contentsOf: [.togglePin, .edit, .duplicate, .delete])
            return actions
        }
        if snippet.isAITransformSnippet {
            return [.expand, .togglePin, .edit, .duplicate, .delete]
        }
        var actions: [SnippetAction] = [.expand, .copy]
        if canReadAloud {
            actions.append(.readAloud)
        }
        actions.append(contentsOf: [.togglePin, .edit, .duplicate, .delete])
        return actions
    }

    /// Result of committing a palette row.
    enum Pick {
        case snippet(SnippetModel, action: SnippetAction = .expand)
        /// `insertText` is non-empty for date/clipboard inserts; empty for AI / navigate.
        case command(PaletteCommand, insertText: String)
    }

    private static var panel: FormKeyablePanel?
    private static var controller: InlineSearchController?
    private static var activeSessionID: UUID?
    private static var activeSourceApp: NSRunningApplication?

    /// Test hooks for deterministic verification of source-app reactivation on `toggle` close.
    static var sourceAppProviderForTesting: (() -> NSRunningApplication?)?
    static var sourceAppActivatorForTesting: ((NSRunningApplication) -> Void)?
    static var activePanelForTesting: FormKeyablePanel? { panel }

    /// The open whose selection read is in flight. `open` reads off main and builds the panel when
    /// the read lands, so between the two there is no panel and `isOpen` is false. Only the open
    /// holding the current generation may build; `close` advances it, cancelling a pending open.
    private static var openGeneration: UInt64 = 0
    private static var isOpening = false

    static var isOpen: Bool { panel?.isVisible == true }

    static func toggle(
        store: SnippetStore = .shared,
        loc: LocalizationManager = .shared,
        mode: Mode = .insert,
        onPick: @escaping (Pick, NSRunningApplication?, SelectionReader.Outcome) -> Void
    ) {
        // A second press while the first is still reading is "never mind", exactly as it is once
        // the panel is up — not a second palette queued behind the first.
        if isOpen || isOpening {
            let priorApp = activeSourceApp
            let sessionID = activeSessionID
            openGeneration &+= 1
            isOpening = false
            clearLocalState()
            InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                sessionID: sessionID,
                kind: .inlineSearch,
                mode: .cancel,
                sourceApp: priorApp,
                sourceAppActivator: sourceAppActivatorForTesting
            )
        } else {
            open(store: store, loc: loc, mode: mode, onPick: onPick)
        }
    }

    static func close() {
        openGeneration &+= 1
        isOpening = false
        let sessionID = activeSessionID
        clearLocalState()
        InteractiveOverlayCoordinator.shared.dismiss(
            sessionID: sessionID,
            kind: .inlineSearch
        )
    }

    private static func clearLocalState() {
        activeSourceApp = nil
        activeSessionID = nil
        panel = nil
        controller = nil
    }

    /// Selection state, reduced to what ranking needs.
    ///
    /// Only a real, non-empty selection counts. Every `SelectionReader` failure — Accessibility
    /// revoked, secure input, a muted app, nothing focused — means we do not know that text is
    /// selected, and promoting transforms on a guess would put rows the user cannot act on
    /// above the ones they can.
    static func context(
        for outcome: SelectionReader.Outcome
    ) -> CommandPaletteCatalog.PaletteContext {
        guard let result = outcome.result,
              !result.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .none
        }
        return .selection
    }

    static func open(
        store: SnippetStore = .shared,
        loc: LocalizationManager = .shared,
        mode: Mode = .insert,
        onPick: @escaping (Pick, NSRunningApplication?, SelectionReader.Outcome) -> Void
    ) {
        // Explicit opens must show the requested mode even when another palette is up.
        // Release the previous panel's matching suspension and dismissal observers first.
        close()
        let sourceApp = sourceAppProviderForTesting?() ?? NSWorkspace.shared.frontmostApplication
        activeSourceApp = sourceApp
        let effectiveMode = resolvedMode(requested: mode, sourceApp: sourceApp)
        let isSourceAppMuted = AppMuteStore.shared.isMutedInCurrentContext(sourceApp?.bundleIdentifier)
        let scopeContext = capturedScopeContext(sourceApp: sourceApp)
        let sourceBundleID = sourceApp?.bundleIdentifier ?? scopeContext?.bundleID
        let sourcePageHost = AISourcePageHostResolver.host(ofPage: scopeContext?.browserURL)
        // Read the selection HERE, before the floating panel takes key focus in `present`.
        // `SelectionReader` resolves the *system-wide* focused element,
        // so once our own panel is key it reads the search field — never the user's text.
        // Any later read from a palette command is therefore guaranteed to return nil.
        //
        // The read runs off main, so the panel is built in its completion and nowhere else:
        // activating before the read lands would have it read our own search field.
        //
        // The whole `Outcome` is carried, not just the text: the failure reason is what the
        // command handlers need to tell the user why, and it can only be captured here.
        openGeneration &+= 1
        let generation = openGeneration
        isOpening = true
        SelectionReader.readSelectionWithSecureFocusSnapshot { sourceSelection, isSourceFocusSecure in
            guard generation == openGeneration else { return }
            isOpening = false
            present(
                store: store,
                loc: loc,
                mode: effectiveMode,
                sourceApp: sourceApp,
                sourceBundleID: sourceBundleID,
                sourcePageHost: sourcePageHost,
                sourceSelection: sourceSelection,
                isSourceFocusSecure: isSourceFocusSecure,
                scopeContext: scopeContext,
                isSourceAppMuted: isSourceAppMuted,
                onPick: onPick
            )
        }
    }

    static let collapsedPanelWidth: CGFloat = 640
    static let expandedPanelWidth: CGFloat = 880
    static let panelHeight: CGFloat = 460
    static let previewPaneWidth: CGFloat = 240

    private static func present(
        store: SnippetStore,
        loc: LocalizationManager,
        mode: Mode,
        sourceApp: NSRunningApplication?,
        sourceBundleID: String?,
        sourcePageHost: String?,
        sourceSelection: SelectionReader.Outcome,
        isSourceFocusSecure: Bool,
        scopeContext: ScopeMatchContext?,
        isSourceAppMuted: Bool,
        onPick: @escaping (Pick, NSRunningApplication?, SelectionReader.Outcome) -> Void
    ) {
        // `present` is a nonisolated entry point that AppKit always calls on the main thread;
        // `AdaptiveFloatingPanelLayout` and `ThemeEngine` are explicitly `@MainActor`.
        let initialSize = MainActor.assumeIsolated {
            AdaptiveFloatingPanelLayout.scaledSize(
                base: NSSize(width: collapsedPanelWidth, height: panelHeight),
                snapshot: ThemeEngine.shared.snapshot,
                visibleFrame: AdaptiveFloatingPanelLayout.activeVisibleFrame()
            )
        }
        let panel = InteractiveOverlayCoordinator.shared.makePanel(
            contentRect: NSRect(origin: .zero, size: initialSize),
            keyboardPolicy: .inlineSearchPalette,
            title: loc.s(mode.titleKey)
        )

        var presentedSessionID: UUID?
        let controller = InlineSearchController(
            store: store,
            loc: loc,
            mode: mode,
            context: InlineSearchPanel.context(for: sourceSelection),
            scopeContext: scopeContext,
            isSourceAppMuted: isSourceAppMuted,
            sourceAppBundleID: sourceBundleID,
            sourcePageHost: sourcePageHost,
            isSourceFocusSecure: isSourceFocusSecure,
            onPick: { pick in
                close()
                onPick(pick, sourceApp, sourceSelection)
            },
            onCancel: {
                openGeneration &+= 1
                isOpening = false
                let sessionID = presentedSessionID ?? activeSessionID
                clearLocalState()
                InteractiveOverlayCoordinator.shared.dismissAndRestoreFocus(
                    sessionID: sessionID,
                    kind: .inlineSearch,
                    mode: .cancel,
                    sourceApp: sourceApp,
                    sourceAppActivator: sourceAppActivatorForTesting
                )
            },
            onOpenSecrets: { beginAdding in
                close()
                guard let delegate = NSApp.delegate as? AppDelegate else { return }
                delegate.openSecretManager(beginAdding: beginAdding)
            }
        )
        panel.contentView = controller.view
        panel.submitHandler = { [weak controller] in
            controller?.expandSelected()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancel()
        }
        panel.shortcutHandler = { [weak controller] shortcut, _ in
            controller?.handleKeyboardShortcut(shortcut) ?? false
        }
        panel.moveSelectionHandler = { [weak controller] delta in
            controller?.moveSelection(by: delta) ?? false
        }
        panel.isModalPopoverOpenHandler = { [weak controller] in
            controller?.isActionPopoverOpen ?? false
        }
        panel.dismissModalPopoverHandler = { [weak controller] in
            controller?.closeActionPopover(restoreFocus: true)
        }
        panel.moveModalPopoverSelectionHandler = { [weak controller] delta in
            controller?.moveActionPopoverSelection(by: delta)
        }
        panel.commitModalPopoverSelectionHandler = { [weak controller] in
            controller?.commitSelectedPopoverAction()
        }
        FloatingPanelChrome.positionNearTop(panel)

        self.panel = panel
        self.controller = controller
        let session = InteractiveOverlayCoordinator.shared.present(
            kind: .inlineSearch,
            panel: panel,
            sourceApp: sourceApp,
            accessibleController: controller,
            afterOrder: {
                controller.focusSearch()
                FloatingPanelChrome.animateIn(panel)
            },
            onOutsideDismiss: {
                close()
            },
            onSuperseded: {
                clearLocalState()
            },
            onWindowClosed: {
                clearLocalState()
            }
        )
        presentedSessionID = session.id
        if self.panel === panel {
            activeSessionID = session.id
        }
        OnboardingChecklistStore.shared.markSearchPaletteOpened()
    }
}

// MARK: - Header cell

final class PaletteHeaderCellView: NSView {
    private let label = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(section: PaletteSection, loc: LocalizationManager) {
        let title = loc.s(section.titleKey)
        label.stringValue = title.uppercased()
        dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .staticText, label: title))
    }
}

// MARK: - Result cell

/// One result row: crimson trigger/badge pill, title + preview, section/group tag, ⌘n jump hint.
final class SearchHitCellView: NSView, ThemeReactive {
    private enum ConfiguredContent {
        case command(PaletteCommandHit, jumpNumber: Int?, loc: LocalizationManager)
        case snippet(SearchHit, jumpNumber: Int?, copiesOnReturn: Bool)
    }

    let triggerPill = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .caption, weight: .bold, family: .monospaced, truncates: true)
    let aliasBadge = PillBadgeView(text: "", tint: DevTypeTheme.textSecondary, style: .micro, weight: .semibold, family: .monospaced, truncates: false)
    let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    let previewLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary)
    let groupLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
    let jumpCap = KeyCapView("")
    private var titleLeadingToTriggerConstraint: NSLayoutConstraint?
    private var titleLeadingToAliasBadgeConstraint: NSLayoutConstraint?
    private var trailingToGroupConstraints: [NSLayoutConstraint] = []
    private var trailingToJumpCapConstraints: [NSLayoutConstraint] = []
    private var lastConfiguredContent: ConfiguredContent?
    private var lastRenderedSnapshot: ThemeSnapshot?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.lineBreakMode = .byTruncatingTail
        previewLabel.lineBreakMode = .byTruncatingTail
        groupLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        previewLabel.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        previewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aliasBadge.setContentHuggingPriority(.required, for: .horizontal)
        aliasBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        aliasBadge.isHidden = true
        jumpCap.isHidden = true

        addSubview(triggerPill)
        addSubview(aliasBadge)
        addSubview(titleLabel)
        addSubview(previewLabel)
        addSubview(groupLabel)
        addSubview(jumpCap)

        trailingToGroupConstraints = [
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: groupLabel.leadingAnchor, constant: -10),
            previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: groupLabel.leadingAnchor, constant: -10)
        ]
        // A label's frame extends past its alignment rect (AppKit pads text fields 2pt each
        // side), and anchors constrain the alignment rect. Add that padding so the visible gap
        // before the jump cap is the full 8pt rather than 6pt.
        trailingToJumpCapConstraints = [
            titleLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: jumpCap.leadingAnchor,
                constant: -(8 + titleLabel.alignmentRectInsets.right)
            ),
            previewLabel.trailingAnchor.constraint(
                lessThanOrEqualTo: jumpCap.leadingAnchor,
                constant: -(8 + previewLabel.alignmentRectInsets.right)
            )
        ]

        let titleLeadingToTrigger = titleLabel.leadingAnchor.constraint(equalTo: triggerPill.trailingAnchor, constant: 12)
        let titleLeadingToAliasBadge = titleLabel.leadingAnchor.constraint(equalTo: aliasBadge.trailingAnchor, constant: 8)
        titleLeadingToTriggerConstraint = titleLeadingToTrigger
        titleLeadingToAliasBadgeConstraint = titleLeadingToAliasBadge

        NSLayoutConstraint.activate([
            triggerPill.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            triggerPill.centerYAnchor.constraint(equalTo: centerYAnchor),

            aliasBadge.leadingAnchor.constraint(equalTo: triggerPill.trailingAnchor, constant: 4),
            aliasBadge.centerYAnchor.constraint(equalTo: centerYAnchor),

            titleLeadingToTrigger,
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),

            previewLabel.leadingAnchor.constraint(equalTo: titleLabel.leadingAnchor),
            previewLabel.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 1),

            jumpCap.trailingAnchor.constraint(equalTo: groupLabel.leadingAnchor, constant: -6),
            jumpCap.centerYAnchor.constraint(equalTo: centerYAnchor),

            groupLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            groupLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ] + trailingToGroupConstraints)

        triggerPill.dtBindWidth(base: 92)
        groupLabel.dtBindWidth(base: 88)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        refreshForTheme(snapshot)
    }

    /// Re-renders highlighted attributed strings using `snapshot` so live Dynamic Type
    /// broadcasts update baked-in `NSAttributedString` fonts without reloading the table.
    func refreshForTheme(_ snapshot: ThemeSnapshot) {
        guard lastRenderedSnapshot != snapshot, let content = lastConfiguredContent else { return }
        switch content {
        case .command(let hit, let jumpNumber, let loc):
            renderCommand(hit, jumpNumber: jumpNumber, loc: loc, snapshot: snapshot)
        case .snippet(let hit, let jumpNumber, let copiesOnReturn):
            renderSnippet(with: hit, jumpNumber: jumpNumber, copiesOnReturn: copiesOnReturn, snapshot: snapshot)
        }
    }

    func configureCommand(_ hit: PaletteCommandHit, jumpNumber: Int?, loc: LocalizationManager) {
        lastConfiguredContent = .command(hit, jumpNumber: jumpNumber, loc: loc)
        renderCommand(hit, jumpNumber: jumpNumber, loc: loc, snapshot: ThemeEngine.shared.snapshot)
    }

    private func renderCommand(
        _ hit: PaletteCommandHit,
        jumpNumber: Int?,
        loc: LocalizationManager,
        snapshot: ThemeSnapshot
    ) {
        lastRenderedSnapshot = snapshot
        alphaValue = 1.0
        let tint: NSColor
        switch hit.command.section {
        case .ai: tint = DevTypeTheme.accentBright
        case .commands: tint = DevTypeTheme.accent
        case .snippets, .pinned, .otherApps: tint = DevTypeTheme.accent
        }
        let triggerText = hit.command.trigger.isEmpty ? "·" : hit.command.trigger
        triggerPill.update(text: triggerText, tint: hit.isEnabled ? tint : DevTypeTheme.textTertiary)
        triggerPill.toolTip = hit.command.trigger
        setAliasBadgeVisible(false)
        aliasBadge.toolTip = nil

        titleLabel.textColor = hit.isEnabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        titleLabel.stringValue = loc.s(hit.command.titleKey)

        previewLabel.textColor = DevTypeTheme.textSecondary
        if let reason = hit.disabledReason, !reason.isEmpty {
            previewLabel.stringValue = reason
        } else {
            previewLabel.stringValue = hit.preview
        }

        groupLabel.textColor = DevTypeTheme.textTertiary
        groupLabel.stringValue = loc.s(hit.command.section.titleKey)
        groupLabel.toolTip = groupLabel.stringValue

        installJumpCap(hit.isEnabled ? jumpNumber : nil)

        let spokenValue: String? = (hit.disabledReason?.isEmpty == false) ? hit.disabledReason : hit.preview
        let spokenHelp: String? = hit.isEnabled
            ? (jumpNumber.map { loc.s("ax.searchRow.help", $0) } ?? loc.s("ax.searchRow.helpNoJump"))
            : nil
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: loc.s("ax.paletteRow.command", triggerText, loc.s(hit.command.titleKey), loc.s(hit.command.section.titleKey)),
                value: spokenValue,
                help: spokenHelp,
                isEnabled: hit.isEnabled
            )
        )
    }

    func configureSnippet(with hit: SearchHit, jumpNumber: Int?, copiesOnReturn: Bool = false) {
        lastConfiguredContent = .snippet(hit, jumpNumber: jumpNumber, copiesOnReturn: copiesOnReturn)
        renderSnippet(
            with: hit,
            jumpNumber: jumpNumber,
            copiesOnReturn: copiesOnReturn,
            snapshot: ThemeEngine.shared.snapshot
        )
    }

    private func renderSnippet(
        with hit: SearchHit,
        jumpNumber: Int?,
        copiesOnReturn: Bool,
        snapshot: ThemeSnapshot
    ) {
        lastRenderedSnapshot = snapshot
        let loc = LocalizationManager.shared
        let isDimmed = !hit.snippet.enabled || hit.isOutOfScope
        alphaValue = hit.isOutOfScope ? 0.65 : 1.0
        let tint = isDimmed ? DevTypeTheme.statusGray : DevTypeTheme.accent
        let resolvedTrigger = hit.effectiveTrigger
        let triggerText = resolvedTrigger.isEmpty ? "·" : resolvedTrigger

        if let attributed = Self.highlighted(
            triggerText,
            field: .trigger,
            in: hit,
            font: snapshot.font(for: .caption, weight: .bold, family: .monospaced),
            color: tint
        ) {
            triggerPill.update(attributed: attributed, tint: tint)
        } else {
            triggerPill.update(text: triggerText, tint: tint)
        }

        let allTriggers = Self.deduplicatedTriggers(for: hit)
        let otherTriggerCount = max(0, allTriggers.count - 1)
        let allTriggersText = allTriggers.joined(separator: ", ")
        if !resolvedTrigger.isEmpty, otherTriggerCount > 0 {
            let matchedAlias = allTriggers.first != resolvedTrigger
            let badgeTint: NSColor
            if isDimmed {
                badgeTint = DevTypeTheme.statusGray
            } else if matchedAlias {
                badgeTint = DevTypeTheme.accent
            } else {
                badgeTint = DevTypeTheme.textSecondary
            }
            aliasBadge.update(text: "+\(otherTriggerCount)", tint: badgeTint)
            aliasBadge.toolTip = allTriggersText
            setAliasBadgeVisible(true)
            triggerPill.toolTip = allTriggersText
        } else {
            setAliasBadgeVisible(false)
            aliasBadge.toolTip = nil
            triggerPill.toolTip = resolvedTrigger.isEmpty ? nil : resolvedTrigger
        }

        let titleColor = isDimmed ? DevTypeTheme.textTertiary : DevTypeTheme.textPrimary
        titleLabel.textColor = titleColor
        if let attributed = Self.highlighted(
            hit.snippet.displayTitle,
            field: .title,
            in: hit,
            font: snapshot.font(for: .body, weight: .semibold),
            color: titleColor
        ) {
            titleLabel.attributedStringValue = attributed
        } else {
            titleLabel.stringValue = hit.snippet.displayTitle
        }

        let previewColor = hit.isOutOfScope ? DevTypeTheme.textTertiary : DevTypeTheme.textSecondary
        let previewText: String
        if hit.snippet.isImageSnippet {
            previewText = "🖼 \(hit.snippet.imagePath)"
            previewLabel.textColor = previewColor
            previewLabel.stringValue = previewText
        } else if hit.snippet.isSecret {
            previewText = "🔑 \(hit.snippet.maskedReplacement)"
            previewLabel.textColor = previewColor
            previewLabel.stringValue = previewText
        } else if hit.snippet.isAITransformSnippet {
            let trimmedTransform = hit.snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines)
            let transformLabel = AITransformKind.named(trimmedTransform).map { loc.s($0.localizationKey) }
                ?? trimmedTransform
            previewText = "✨ \(loc.s("snippet.ai.preview", transformLabel))"
            previewLabel.textColor = previewColor
            previewLabel.stringValue = previewText
        } else {
            previewText = MacroPreview.render(hit.snippet.replacementText)
                .replacingOccurrences(of: "\n", with: " ")
                .trimmingCharacters(in: .whitespaces)
            if previewText == hit.snippet.replacementText,
               let attributed = Self.highlighted(
                   previewText,
                   field: .content,
                   in: hit,
                   font: snapshot.font(for: .caption2),
                   color: previewColor
               ) {
                previewLabel.attributedStringValue = attributed
            } else {
                previewLabel.textColor = previewColor
                previewLabel.stringValue = previewText
            }
        }

        if let attributed = Self.highlighted(
            hit.groupName,
            field: .group,
            in: hit,
            font: snapshot.font(for: .tiny, weight: .medium),
            color: DevTypeTheme.textTertiary
        ) {
            groupLabel.attributedStringValue = attributed
        } else {
            groupLabel.textColor = DevTypeTheme.textTertiary
            groupLabel.stringValue = hit.groupName
        }
        groupLabel.toolTip = hit.groupName

        installJumpCap(jumpNumber)

        let spokenTrigger: String
        if resolvedTrigger.isEmpty {
            spokenTrigger = loc.s("ax.noTrigger")
        } else if allTriggers.count > 1 {
            spokenTrigger = allTriggersText
        } else {
            spokenTrigger = resolvedTrigger
        }
        let spokenDetail = hit.snippet.isImageSnippet ? loc.s("ax.searchRow.image") : previewText
        let labelKey = hit.snippet.enabled ? "ax.searchRow" : "ax.searchRow.disabled"
        let effectiveCopyMode = copiesOnReturn || hit.isOutOfScope
        let helpText: String
        if effectiveCopyMode {
            helpText = jumpNumber.map { loc.s("ax.searchRow.copyHelp", $0) }
                ?? loc.s("ax.searchRow.copyHelpNoJump")
        } else {
            helpText = jumpNumber.map { loc.s("ax.searchRow.help", $0) }
                ?? loc.s("ax.searchRow.helpNoJump")
        }
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: loc.s(labelKey, spokenTrigger, hit.snippet.displayTitle, hit.groupName),
                value: spokenDetail,
                help: helpText,
                isEnabled: true
            )
        )
    }

    private func setAliasBadgeVisible(_ visible: Bool) {
        aliasBadge.isHidden = !visible
        titleLeadingToTriggerConstraint?.isActive = !visible
        titleLeadingToAliasBadgeConstraint?.isActive = visible
    }

    private static func deduplicatedTriggers(for hit: SearchHit) -> [String] {
        guard !hit.effectiveTrigger.isEmpty, !hit.snippet.isSecret, hit.snippet.isLiteralTrigger else {
            return hit.effectiveTrigger.isEmpty ? [] : [hit.effectiveTrigger]
        }
        var result: [String] = []
        var seen: Set<String> = []
        let candidates = hit.effectiveTriggers.isEmpty ? [hit.effectiveTrigger] : hit.effectiveTriggers
        for trigger in candidates {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        let trimmedMatched = hit.effectiveTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMatched.isEmpty, seen.insert(trimmedMatched).inserted {
            result.append(trimmedMatched)
        }
        return result
    }

    private func installJumpCap(_ jumpNumber: Int?) {
        if let jumpNumber {
            jumpCap.update(text: "⌘\(jumpNumber)")
            jumpCap.isHidden = false
            NSLayoutConstraint.deactivate(trailingToGroupConstraints)
            NSLayoutConstraint.activate(trailingToJumpCapConstraints)
        } else {
            jumpCap.isHidden = true
            NSLayoutConstraint.deactivate(trailingToJumpCapConstraints)
            NSLayoutConstraint.activate(trailingToGroupConstraints)
        }
    }

    private static func highlighted(
        _ text: String,
        field: SearchField,
        in hit: SearchHit,
        font: NSFont,
        color: NSColor
    ) -> NSAttributedString? {
        guard !text.isEmpty,
              let highlight = hit.highlights.first(where: { $0.field == field }),
              !highlight.ranges.isEmpty else { return nil }
        let ranges = SnippetSearch.utf16Ranges(highlight.ranges, in: text)
        guard !ranges.isEmpty else { return nil }

        let attributed = NSMutableAttributedString(
            string: text,
            attributes: [.font: font, .foregroundColor: color]
        )
        let full = NSRange(location: 0, length: attributed.length)
        let emphasis = DevTypeTheme.accentBright
        let emphasisFont = NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
        let attributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: emphasis,
            .backgroundColor: emphasis.withAlphaComponent(0.18),
            .font: emphasisFont
        ]
        for range in ranges {
            let clamped = NSIntersectionRange(range, full)
            guard clamped.length > 0 else { continue }
            attributed.addAttributes(attributes, range: clamped)
        }
        return attributed
    }
}

// MARK: - Controller

final class InlineSearchController: AccessiblePanelController, NSTableViewDataSource, NSTableViewDelegate, NSTextFieldDelegate, ThemeReactive {
    typealias RoutingEngineProvider = @Sendable (
        @escaping PaletteToolRouter.ToolCallObserver
    ) -> PaletteToolRouter.RoutingEngine?

    private let store: SnippetStore
    private let loc: LocalizationManager
    private let mode: InlineSearchPanel.Mode
    /// What was true in the app behind us when the palette opened. Captured once, because a
    /// live re-read would resolve to our own search field the moment the panel takes key.
    private let context: CommandPaletteCatalog.PaletteContext
    private let scopeContext: ScopeMatchContext?
    private let isSourceAppMuted: Bool
    private let sourceAppBundleID: String?
    private let sourcePageHost: String?
    private let isSourceFocusSecure: Bool
    private let appRuleStore: AppRuleStore
    private let routingEngineProvider: RoutingEngineProvider?
    private let speechController: SpeechPlaybackControlling
    private let pasteboardBroker: PasteboardBroker
    private let onPick: (InlineSearchPanel.Pick) -> Void
    private let onCancel: () -> Void
    /// Leaves the palette for the Secrets window; `true` also starts a new secret there.
    private let onOpenSecrets: ((Bool) -> Void)?

    private var groups: [SnippetGroup] = []
    /// `SnippetStore.libraryRevision` identifying `groups` — set only when `groups` *is* the
    /// store's library. A filtered view (secrets-only mode) is a different list carrying the
    /// same revision, and `SnippetSearch`'s index cache is process-wide, so that case must fall
    /// back to fingerprinting rather than claim an identity it does not have.
    private var groupsRevision: UInt64?
    private var rows: [PaletteListRow] = []
    private var selection = 0
    private var didFinish = false
    private var listenerToken: UUID?
    private var speechObserverToken: UUID?
    private var speechEnabledObserver: NSObjectProtocol?
    /// Clipboard text + changeCount + broker ownership — refreshed on open / when state moves (not every keystroke).
    private var cachedClipboard: String?
    private var cachedClipboardChangeCount: Int = -1
    private var cachedClipboardBrokerOwned = false

    var cachedClipboardPreview: String? { cachedClipboard }
    private var semanticBoostIDs: [String] = []
    private var routedResult: PaletteToolRouter.Routed?
    private var routingTask: Task<Void, Never>?
    /// The Lappi caller for this palette: asks when enabled, records when enabled, and pairs
    /// the routing decision with the row the user ends on. Admission only (contract §3).
    private let lappi: LappiPaletteRouting
    private var semanticWorkItem: DispatchWorkItem?
    private var aiDisabledReason: String?

    var routingDebounceNanosecondsForTesting: UInt64 = UInt64(PaletteToolRouter.debounceMilliseconds) * 1_000_000
    var routingTaskForTesting: Task<Void, Never>? { routingTask }
    var aiDisabledReasonForTesting: String? { aiDisabledReason }

    let searchField = ThemedTextField(style: .largeTitle, weight: .light, minimumHeight: 30)
    let tableView = NSTableView()
    private let countLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .medium, color: DevTypeTheme.textTertiary)
    private var primaryActionHintLabel: NSTextField?
    private lazy var actionsButton = PaletteFooterActionsButton(
        title: loc.s("search.hint.actions"),
        target: self,
        action: #selector(toggleActionPopover)
    )
    private lazy var actionPopover = PaletteActionPopoverView { [weak self] action in
        self?.commitSnippetAction(action)
    }

    private let emptyState = NSView()
    /// The way out of a secrets palette with nothing to copy.
    private lazy var emptyActionButton = CapsuleButton(
        title: loc.s("secrets.search.empty.add"),
        symbol: "key.fill",
        style: .secondary,
        target: self,
        action: #selector(runEmptyAction)
    )
    private var emptyAction = EmptyAction.none
    private var scrollView = NSScrollView()
    let previewPane = PalettePreviewPaneView()
    private let previewDivider = DevTypeTheme.makeHairline(axis: .vertical)
    private var scrollViewTrailingToRootConstraint: NSLayoutConstraint?
    private var scrollViewTrailingToDividerConstraint: NSLayoutConstraint?
    private var previewWidthConstraint: NSLayoutConstraint?
    private var actionPopoverWidthConstraint: NSLayoutConstraint?
    private(set) var isPreviewVisible = false

    init(
        store: SnippetStore,
        loc: LocalizationManager,
        mode: InlineSearchPanel.Mode = .insert,
        context: CommandPaletteCatalog.PaletteContext = .none,
        scopeContext: ScopeMatchContext? = nil,
        isSourceAppMuted: Bool = false,
        sourceAppBundleID: String? = nil,
        sourcePageHost: String? = nil,
        isSourceFocusSecure: Bool = false,
        appRuleStore: AppRuleStore = .shared,
        lappi: LappiPaletteRouting? = nil,
        routingEngineProvider: RoutingEngineProvider? = nil,
        speechController: SpeechPlaybackControlling = VoiceSpeechController.shared,
        pasteboardBroker: PasteboardBroker = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onPick: @escaping (InlineSearchPanel.Pick) -> Void,
        onCancel: @escaping () -> Void,
        onOpenSecrets: ((Bool) -> Void)? = nil
    ) {
        let resolvedBundleID = sourceAppBundleID ?? scopeContext?.bundleID
        let resolvedPageHost = sourcePageHost ?? AISourcePageHostResolver.host(ofPage: scopeContext?.browserURL)
        self.store = store
        self.loc = loc
        self.mode = mode
        self.context = context
        self.scopeContext = scopeContext
        self.isSourceAppMuted = isSourceAppMuted
        self.sourceAppBundleID = resolvedBundleID
        self.sourcePageHost = resolvedPageHost
        self.isSourceFocusSecure = isSourceFocusSecure
        self.appRuleStore = appRuleStore
        self.routingEngineProvider = routingEngineProvider
        self.lappi = lappi ?? LappiPaletteRouting(
            environment: .live(
                sourceAppBundleID: resolvedBundleID,
                pageHost: resolvedPageHost,
                windowTitle: scopeContext?.windowTitle,
                browserURL: scopeContext?.browserURL,
                wasSourceFocusSecure: isSourceFocusSecure,
                appRuleStore: appRuleStore
            )
        )
        self.speechController = speechController
        self.pasteboardBroker = pasteboardBroker
        self.onPick = onPick
        self.onCancel = onCancel
        self.onOpenSecrets = onOpenSecrets
        aiDisabledReason = Self.resolvedAIDisabledReason(
            localeDisabledReason: AILocaleSupport.disabledReason(loc: loc),
            sourceAppBundleID: resolvedBundleID,
            sourcePageHost: resolvedPageHost,
            windowTitle: scopeContext?.windowTitle,
            browserURL: scopeContext?.browserURL,
            appRuleStore: appRuleStore,
            loc: loc
        )
        super.init(announcementCoordinator: announcementCoordinator)
    }

    private var isSourceAppAIBlocked: Bool {
        appRuleStore.resolvedAIEgressPolicy(
            for: sourceAppBundleID,
            pageHost: sourcePageHost,
            windowTitle: scopeContext?.windowTitle,
            browserURL: scopeContext?.browserURL
        ) == .blockAI
    }

    /// Resolves the palette's AI disabled reason, preserving locale-level disables first and
    /// falling back to the App Rules Block AI message when the source app policy is `.blockAI`.
    nonisolated static func resolvedAIDisabledReason(
        localeDisabledReason: String?,
        sourceAppBundleID: String?,
        sourcePageHost: String?,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        appRuleStore: AppRuleStore = .shared,
        loc: LocalizationManager = .shared
    ) -> String? {
        if let localeDisabledReason {
            return localeDisabledReason
        }
        if appRuleStore.resolvedAIEgressPolicy(
            for: sourceAppBundleID,
            pageHost: sourcePageHost,
            windowTitle: windowTitle,
            browserURL: browserURL
        ) == .blockAI {
            return loc.s("ai.error.egressBlocked.appPolicyBlocked")
        }
        return nil
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    deinit {
        if let listenerToken { store.removeListener(token: listenerToken) }
        if let speechObserverToken { speechController.removeStateObserver(speechObserverToken) }
        if let speechEnabledObserver { NotificationCenter.default.removeObserver(speechEnabledObserver) }
    }

    override func loadView() {
        let glass = AdaptivePanelContainer(
            cornerRadius: DevTypeTheme.Radius.panel,
            material: .popover,
            blendingMode: .behindWindow,
            prefersLiquidGlass: true,
            glassTintProvider: { DevTypeTheme.accent.withAlphaComponent(0.10) },
            translucentOverlayProvider: { DevTypeTheme.accent.withAlphaComponent(0.10) },
            borderColorProvider: { snapshot in
                snapshot.increaseContrast ? DevTypeTheme.contrastOverlay(0.45) : DevTypeTheme.hairline
            }
        )
        let initialSize = AdaptiveFloatingPanelLayout.scaledSize(
            base: NSSize(
                width: InlineSearchPanel.collapsedPanelWidth,
                height: InlineSearchPanel.panelHeight
            ),
            snapshot: ThemeEngine.shared.snapshot,
            visibleFrame: AdaptiveFloatingPanelLayout.activeVisibleFrame()
        )
        glass.frame = NSRect(origin: .zero, size: initialSize)
        let root = glass.contentView

        let magnifier = NSImageView()
        magnifier.translatesAutoresizingMaskIntoConstraints = false
        magnifier.image = DevTypeTheme.symbol("magnifyingglass", size: 17, weight: .medium, color: DevTypeTheme.accent)
        magnifier.imageScaling = .scaleProportionallyUpOrDown

        searchField.setThemedPlaceholder(loc.s(mode.placeholderKey))
        searchField.delegate = self
        searchField.textColor = DevTypeTheme.textPrimary
        searchField.isBezeled = false
        searchField.drawsBackground = false
        searchField.focusRingType = .exterior

        let escCap = KeyCapView("esc")
        root.addSubview(magnifier)
        root.addSubview(searchField)
        root.addSubview(escCap)

        var mutedBadge: PillBadgeView?
        if isSourceAppMuted {
            let badge = PillBadgeView(
                text: loc.s("palette.muted.badge"),
                tint: DevTypeTheme.statusOrange,
                showsDot: true,
                style: .micro,
                weight: .semibold,
                statusSymbol: "speaker.slash.fill"
            )
            badge.identifier = NSUserInterfaceItemIdentifier("inlineSearch.mutedAppBadge")
            badge.toolTip = loc.s("palette.muted.tooltip")
            badge.dtSetAccessibilityElement(true)
            badge.setAccessibilityRole(.staticText)
            badge.setAccessibilityLabel(loc.s("palette.muted.tooltip"))
            root.addSubview(badge)
            mutedBadge = badge
        }

        let divider = DevTypeTheme.makeHairline()
        root.addSubview(divider)

        scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        tableView.headerView = nil
        tableView.dtBindRowHeight(base: 48)
        tableView.intercellSpacing = NSSize(width: 0, height: 2)
        tableView.backgroundColor = .clear
        tableView.selectionHighlightStyle = .regular
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = mode.copiesSelection ? #selector(commitClickedRow) : nil
        tableView.doubleAction = #selector(commitClickedRow)
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row")))
        tableView.setAccessibilityLabel(loc.s("ax.searchResults"))
        searchField.setAccessibilityLabel(loc.s(mode.placeholderKey))
        searchField.toolTip = loc.s("search.syntax.hint")
        magnifier.dtSetAccessibilityElement(false)
        scrollView.documentView = tableView
        root.addSubview(scrollView)

        previewDivider.translatesAutoresizingMaskIntoConstraints = false
        previewDivider.isHidden = !isPreviewVisible
        previewPane.isHidden = !isPreviewVisible
        root.addSubview(previewDivider)
        root.addSubview(previewPane)

        setupEmptyState(in: root)

        let footerDivider = DevTypeTheme.makeHairline()
        root.addSubview(footerDivider)

        let navigateCap = KeyCapView("↑↓")
        let navigateLabel = DevTypeTheme.makeLabel(loc.s("search.hint.navigate"), style: .micro, weight: .medium, color: DevTypeTheme.textTertiary)
        let expandCap = KeyCapView("↩")
        let expandLabel = DevTypeTheme.makeLabel(loc.s(mode.copiesSelection ? "search.hint.copy" : "search.hint.expand"), style: .micro, weight: .medium, color: DevTypeTheme.textTertiary)
        primaryActionHintLabel = expandLabel
        let jumpCap = KeyCapView("⌘1–9")
        let jumpLabel = DevTypeTheme.makeLabel(loc.s("search.hint.jump"), style: .micro, weight: .medium, color: DevTypeTheme.textTertiary)
        let previewCap = KeyCapView("⌘Y")
        let previewLabel = DevTypeTheme.makeLabel(loc.s("search.hint.preview"), style: .micro, weight: .medium, color: DevTypeTheme.textTertiary)
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        let footerStack = NSStackView(views: [
            navigateCap, navigateLabel, expandCap, expandLabel, jumpCap, jumpLabel, previewCap, previewLabel
        ])
        footerStack.orientation = .horizontal
        footerStack.alignment = .centerY
        footerStack.spacing = 6
        footerStack.translatesAutoresizingMaskIntoConstraints = false
        footerStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        actionsButton.isHidden = true
        actionPopover.isHidden = true
        root.addSubview(footerStack)
        root.addSubview(actionsButton)
        root.addSubview(countLabel)
        root.addSubview(actionPopover)

        let trailingToRoot = scrollView.trailingAnchor.constraint(equalTo: root.trailingAnchor)
        let trailingToDivider = scrollView.trailingAnchor.constraint(equalTo: previewDivider.leadingAnchor)
        let initialVisibleFrame = AdaptiveFloatingPanelLayout.activeVisibleFrame()
        let initialPreviewWidth = AdaptiveFloatingPanelLayout.scaledWidth(
            base: InlineSearchPanel.previewPaneWidth,
            snapshot: ThemeEngine.shared.snapshot,
            visibleFrame: initialVisibleFrame
        )
        let initialPopoverWidth = AdaptiveFloatingPanelLayout.scaledWidth(
            base: 240,
            snapshot: ThemeEngine.shared.snapshot,
            visibleFrame: initialVisibleFrame
        )
        let previewWidth = previewPane.widthAnchor.constraint(equalToConstant: initialPreviewWidth)
        let popoverWidth = actionPopover.widthAnchor.constraint(equalToConstant: initialPopoverWidth)
        scrollViewTrailingToRootConstraint = trailingToRoot
        scrollViewTrailingToDividerConstraint = trailingToDivider
        previewWidthConstraint = previewWidth
        actionPopoverWidthConstraint = popoverWidth

        var headerConstraints: [NSLayoutConstraint] = [
            magnifier.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            magnifier.centerYAnchor.constraint(equalTo: searchField.centerYAnchor),
            magnifier.widthAnchor.constraint(equalToConstant: 20),
            magnifier.heightAnchor.constraint(equalToConstant: 20),

            searchField.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            searchField.leadingAnchor.constraint(equalTo: magnifier.trailingAnchor, constant: 10),

            escCap.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            escCap.centerYAnchor.constraint(equalTo: searchField.centerYAnchor)
        ]
        if let mutedBadge {
            headerConstraints.append(contentsOf: [
                searchField.trailingAnchor.constraint(equalTo: mutedBadge.leadingAnchor, constant: -8),
                mutedBadge.trailingAnchor.constraint(equalTo: escCap.leadingAnchor, constant: -8),
                mutedBadge.centerYAnchor.constraint(equalTo: searchField.centerYAnchor)
            ])
        } else {
            headerConstraints.append(
                searchField.trailingAnchor.constraint(equalTo: escCap.leadingAnchor, constant: -10)
            )
        }

        NSLayoutConstraint.activate(headerConstraints + [

            divider.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            divider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            divider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            scrollView.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -4),

            previewDivider.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            previewDivider.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -4),
            previewDivider.trailingAnchor.constraint(equalTo: previewPane.leadingAnchor),

            previewPane.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 4),
            previewPane.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            previewPane.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -4),

            footerDivider.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            footerDivider.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            footerDivider.bottomAnchor.constraint(equalTo: footerStack.topAnchor, constant: -8),

            footerStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            footerStack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -10),

            actionsButton.trailingAnchor.constraint(equalTo: countLabel.leadingAnchor, constant: -10),
            actionsButton.centerYAnchor.constraint(equalTo: footerStack.centerYAnchor),

            countLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            countLabel.centerYAnchor.constraint(equalTo: footerStack.centerYAnchor),

            actionPopover.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -12),
            actionPopover.bottomAnchor.constraint(equalTo: footerDivider.topAnchor, constant: -8),
            popoverWidth
        ])
        trailingToRoot.isActive = !isPreviewVisible
        trailingToDivider.isActive = isPreviewVisible
        previewWidth.isActive = isPreviewVisible

        view = glass
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        applyScaledPanelDimensions(using: snapshot, animate: false)
        tableView.enumerateAvailableRowViews { rowView, _ in
            guard rowView.numberOfColumns > 0,
                  let cell = rowView.view(atColumn: 0) as? SearchHitCellView else {
                return
            }
            cell.refreshForTheme(snapshot)
        }
        view.layoutSubtreeIfNeeded()
    }

    private func applyScaledPanelDimensions(using snapshot: ThemeSnapshot, animate: Bool) {
        let visibleFrame = AdaptiveFloatingPanelLayout.activeVisibleFrame(for: view.window)
        let baseWidth = isPreviewVisible
            ? InlineSearchPanel.expandedPanelWidth
            : InlineSearchPanel.collapsedPanelWidth
        let targetSize = AdaptiveFloatingPanelLayout.scaledSize(
            base: NSSize(width: baseWidth, height: InlineSearchPanel.panelHeight),
            snapshot: snapshot,
            visibleFrame: visibleFrame
        )

        let rawPreviewWidth = AdaptiveFloatingPanelLayout.scaledWidth(
            base: InlineSearchPanel.previewPaneWidth,
            snapshot: snapshot,
            visibleFrame: visibleFrame
        )
        let clampedPreviewWidth = min(rawPreviewWidth, max(160, floor(targetSize.width * 0.45)))
        previewWidthConstraint?.constant = clampedPreviewWidth

        let rawPopoverWidth = AdaptiveFloatingPanelLayout.scaledWidth(
            base: 240,
            snapshot: snapshot,
            visibleFrame: visibleFrame
        )
        actionPopoverWidthConstraint?.constant = min(rawPopoverWidth, max(180, floor(targetSize.width - 24)))

        if let window = view.window {
            let currentFrame = window.frame
            var proposed = NSRect(
                x: currentFrame.midX - targetSize.width / 2,
                y: currentFrame.maxY - targetSize.height,
                width: targetSize.width,
                height: targetSize.height
            )
            if let visibleFrame {
                proposed = AdaptiveFloatingPanelLayout.clampedFrame(proposed, to: visibleFrame, inset: 12)
            }
            window.setFrame(proposed, display: true, animate: animate)
        } else {
            view.frame.size = targetSize
        }
    }

    private func setupEmptyState(in root: NSView) {
        emptyState.translatesAutoresizingMaskIntoConstraints = false
        emptyState.isHidden = true

        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = DevTypeTheme.symbol("text.magnifyingglass", size: 28, weight: .light, color: DevTypeTheme.accent.withAlphaComponent(0.7))
        icon.imageScaling = .scaleProportionallyUpOrDown

        let title = DevTypeTheme.makeLabel(
            loc.s("search.empty.title"),
            style: .body, weight: .semibold,
            color: DevTypeTheme.textSecondary
        )
        title.translatesAutoresizingMaskIntoConstraints = false
        let subtitle = DevTypeTheme.makeLabel(
            loc.s("search.empty.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textTertiary,
            wrapping: true
        )
        subtitle.alignment = .center
        subtitle.translatesAutoresizingMaskIntoConstraints = false
        emptyTitleLabel = title
        emptySubtitleLabel = subtitle

        emptyActionButton.identifier = NSUserInterfaceItemIdentifier("inlineSearch.emptyAction")
        emptyActionButton.isHidden = true
        let stack = NSStackView(views: [icon, title, subtitle, emptyActionButton])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 8
        stack.translatesAutoresizingMaskIntoConstraints = false
        emptyState.addSubview(stack)
        root.addSubview(emptyState)

        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: emptyState.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: emptyState.centerYAnchor),
            subtitle.widthAnchor.constraint(lessThanOrEqualTo: emptyState.widthAnchor, constant: -48),
            emptyState.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            emptyState.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
            emptyState.topAnchor.constraint(equalTo: scrollView.topAnchor),
            emptyState.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor)
        ])
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        adoptLibrary()
        refreshClipboardCache(force: true)
        aiDisabledReason = Self.resolvedAIDisabledReason(
            localeDisabledReason: AILocaleSupport.disabledReason(loc: loc),
            sourceAppBundleID: sourceAppBundleID,
            sourcePageHost: sourcePageHost,
            windowTitle: scopeContext?.windowTitle,
            browserURL: scopeContext?.browserURL,
            appRuleStore: appRuleStore,
            loc: loc
        )
        if let listenerToken {
            store.removeListener(token: listenerToken)
        }
        listenerToken = store.addGroupListener { [weak self] _ in
            DispatchQueue.main.async {
                guard let self else { return }
                // Re-read rather than adopt the delivered array: the groups and the revision
                // that names them have to come from the same lock acquisition, or a save
                // landing in between pairs a new revision with an old library.
                self.adoptLibrary()
                self.refreshHits()
            }
        }
        if let speechObserverToken {
            speechController.removeStateObserver(speechObserverToken)
        }
        speechObserverToken = speechController.addStateObserver { [weak self] _ in
            let update: @MainActor @Sendable () -> Void = { [weak self] in
                self?.refreshHits()
            }
            if Thread.isMainThread {
                update()
            } else {
                DispatchQueue.main.async(execute: update)
            }
        }
        if let speechEnabledObserver {
            NotificationCenter.default.removeObserver(speechEnabledObserver)
        }
        speechEnabledObserver = NotificationCenter.default.addObserver(
            forName: VoicePreferences.speechSynthesisEnabledDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshHits()
        }
        hasLoadedInitialHits = false
        refreshHits()
        hasLoadedInitialHits = true
    }

    override func viewWillDisappear() {
        super.viewWillDisappear()
        announcementCoordinator.reset(clearHistory: true)
        // Closed without a pick or a cancel (focus lost, hotkey toggled it shut): the user
        // left the palette, which is a cancel for the pending routing decision.
        if !didFinish, !isSourceAppAIBlocked, !isSourceFocusSecure {
            lappi.recordOutcome(.cancel, query: CommandPaletteCatalog.boundedQuery(searchField.stringValue))
        }
        didFinish = true
        semanticWorkItem?.cancel()
        // Same reason the semantic work item is cancelled here: a routing round trip
        // outliving the panel would resolve against a search field that is no longer on
        // screen, and hold the single-flight latch against the next time it opens.
        routingTask?.cancel()
        routingTask = nil
        routedResult = nil
        previewPane.stopSpeechPlayback()
        closeActionPopover(restoreFocus: false)
        // Remove here, not just in deinit: every re-appear registered a fresh group
        // listener while the old one stayed live until deallocation — a panel that
        // appears N times leaked N registrations.
        if let listenerToken { store.removeListener(token: listenerToken); self.listenerToken = nil }
        if let speechObserverToken {
            speechController.removeStateObserver(speechObserverToken)
            self.speechObserverToken = nil
        }
        if let speechEnabledObserver {
            NotificationCenter.default.removeObserver(speechEnabledObserver)
            self.speechEnabledObserver = nil
        }
    }

    func focusSearch() {
        view.window?.makeFirstResponder(searchField)
    }

    override var automaticallyFocusesOnAppear: Bool { false }

    override var preferredInitialFocusView: NSView? { searchField }

    override var keyViewLoopSections: [[NSView]] {
        let hasSelectableRows = rows.contains(where: \.isSelectable)
        let tableSection: [NSView] = hasSelectableRows ? [tableView] : []
        let previewSpeechControls: [NSView] = isPreviewVisible
            ? previewPane.speechControlBar.keyLoopControls
            : []
        let previewSection: [NSView] = (isPreviewVisible && !previewPane.bodyScrollView.isHidden)
            ? [previewPane.bodyTextView]
            : []
        return [
            [searchField],
            [emptyActionButton],
            tableSection,
            previewSpeechControls,
            previewSection,
            [actionsButton]
        ]
    }

    func controlTextDidChange(_ obj: Notification) {
        closeActionPopover(restoreFocus: false)
        selection = 0
        refreshHits()
        scheduleSemanticBoost()
        scheduleRouting()
    }

    func refreshClipboardCache(force: Bool = false) {
        let state = pasteboardBroker.currentUserClipboardState()
        guard force
            || state.changeCount != cachedClipboardChangeCount
            || state.holdsPublishedPayload != cachedClipboardBrokerOwned
        else { return }
        cachedClipboardChangeCount = state.changeCount
        cachedClipboardBrokerOwned = state.holdsPublishedPayload
        cachedClipboard = GuardedClipboardReader.readString(from: pasteboardBroker, rejectTransient: true)
    }

    /// Hands a phrase the offline ranking could not match to the on-device model, which
    /// answers by running one of DevType's own tools.
    ///
    /// Off unless the user turned it on. The result arrives as one extra row; every offline
    /// row is computed and shown without waiting for it, so routing can only ever add.
    private func scheduleRouting() {
        routingTask?.cancel()
        routingTask = nil
        let query = searchField.stringValue
        guard mode.showsCommands,
              !isSourceFocusSecure,
              !isSourceAppAIBlocked,
              CommandPaletteCatalog.queryIssue(for: query) == nil,
              PaletteToolRouter.shouldAttemptRouting(
                  query: query,
                  sourceAppBundleID: sourceAppBundleID,
                  pageHost: sourcePageHost,
                  windowTitle: scopeContext?.windowTitle,
                  browserURL: scopeContext?.browserURL,
                  appRuleStore: appRuleStore
              ) else {
            return
        }

        let debounceNanoseconds = routingDebounceNanosecondsForTesting
        let engineProvider = routingEngineProvider
        let bundleID = sourceAppBundleID
        let pageHost = sourcePageHost
        let windowTitle = scopeContext?.windowTitle
        let browserURL = scopeContext?.browserURL
        let ruleStore = appRuleStore
        let lappi = self.lappi

        routingTask = Task { [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard !Task.isCancelled else { return }

            let tools = PaletteToolCallRecorder()
            let engine: PaletteToolRouter.RoutingEngine?
            if let engineProvider {
                engine = engineProvider { tools.note($0) }
            } else {
                var defaultEngine: PaletteToolRouter.RoutingEngine?
                #if canImport(FoundationModels)
                if #available(macOS 26.0, *) {
                    defaultEngine = PaletteToolRouter.foundationModelsEngine(onToolCalled: { tools.note($0) })
                }
                #endif
                engine = defaultEngine
            }
            // No engine is no routing attempt: nothing to ask Lappi about and nothing to record.
            guard let engine else { return }
            let bounded = CommandPaletteCatalog.boundedQuery(query)
            async let asked = lappi.ask(query: bounded)
            let routed = await PaletteToolRouter.route(
                query: query,
                engine: engine,
                sourceAppBundleID: bundleID,
                pageHost: pageHost,
                windowTitle: windowTitle,
                browserURL: browserURL,
                appRuleStore: ruleStore
            )
            let attempt = await asked
            guard !Task.isCancelled else { return }
            if let attempt {
                lappi.recordDecision(
                    ticket: attempt.ticket,
                    tool: tools.firstTool ?? "none",
                    engine: LappiCallerRecord.engineFoundationModels,
                    exchange: attempt.exchange
                )
            }
            let admitted = attempt.map {
                LappiRouteAdmission.admit(routed, reading: $0.exchange.reading, routedTool: tools.firstTool)
            } ?? routed
            guard let admitted else { return }

            DispatchQueue.main.async {
                guard let self, self.searchField.stringValue == admitted.query else { return }
                self.routedResult = admitted
                self.refreshHits()
            }
        }
    }

    private func scheduleSemanticBoost() {
        semanticWorkItem?.cancel()
        guard mode.showsCommands else { return }
        let query = searchField.stringValue
        guard CommandPaletteCatalog.queryIssue(for: query) == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let ids = CommandPaletteCatalog.semanticBoostIDs(for: query, loc: self.loc)
            DispatchQueue.main.async {
                guard self.searchField.stringValue == query else { return }
                self.semanticBoostIDs = ids
                self.refreshHits()
            }
        }
        semanticWorkItem = work
        DispatchQueue.global(qos: .userInitiated).asyncAfter(
            deadline: .now() + .milliseconds(PaletteToolRouter.debounceMilliseconds),
            execute: work
        )
    }

    /// Narrow the library to what this mode is about, before ranking rather than after: the
    /// snippet limit and the relevance scores both operate on this list, so filtering afterwards
    /// would let ordinary snippets crowd the secrets out of the top 40.
    private func visibleGroups(_ groups: [SnippetGroup]) -> [SnippetGroup] {
        guard mode.showsOnlySecrets else { return groups }
        return SecretLibraryFilter.secretsOnly(groups)
    }

    /// Takes the library and the revision naming it in one read.
    private func adoptLibrary() {
        let snapshot = store.loadGroupsWithRevision()
        groups = visibleGroups(snapshot.groups)
        groupsRevision = mode.showsOnlySecrets ? nil : snapshot.revision
    }

    private var emptyTitleLabel: NSTextField?
    private var emptySubtitleLabel: NSTextField?
    var emptyTitleForTesting: String? { emptyState.isHidden ? nil : emptyTitleLabel?.stringValue }
    var emptyActionButtonForTesting: NSButton { emptyActionButton }

    private enum EmptyAction {
        case none
        case addSecret
        case manageSecrets
    }

    private func applyEmptyAction(_ action: EmptyAction) {
        let offered = onOpenSecrets == nil ? EmptyAction.none : action
        emptyAction = offered
        switch offered {
        case .none: break
        case .addSecret: emptyActionButton.title = loc.s("secrets.search.empty.add")
        case .manageSecrets: emptyActionButton.title = loc.s("prefs.secrets.manage")
        }
        setViewVisibility(emptyActionButton, isHidden: offered == .none)
    }

    @objc private func runEmptyAction() {
        let action = emptyAction
        guard action != .none, !didFinish else { return }
        onOpenSecrets?(action == .addSecret)
    }

    private var hasLoadedInitialHits = false

    var displayedRowsForTesting: [PaletteListRow] { rows }

    private func currentRuntimeContext() -> PaletteRuntimeContext {
        let playback: PaletteSpeechState.Playback
        switch speechController.playbackState {
        case .idle: playback = .idle
        case .speaking: playback = .speaking
        case .paused: playback = .paused
        }
        return PaletteRuntimeContext(
            context: context,
            copyMode: mode.copiesSelection,
            aiDisabledReason: aiDisabledReason,
            hasAIUndo: AIUndoStore.hasUndo,
            speechState: PaletteSpeechState(
                isEnabled: speechController.isSpeechSynthesisEnabled,
                playback: playback
            ),
            scopeContext: scopeContext
        )
    }

    private func refreshHits() {
        refreshClipboardCache()
        let query = searchField.stringValue
        let previous = rows
        rows = CommandPaletteCatalog.buildRows(
            query: query,
            groups: groups,
            runtime: currentRuntimeContext(),
            loc: loc,
            usageBoost: { [weak store] snippetID in
                store?.rankBoost(forSnippetID: snippetID) ?? UsageStatsStore.shared.rankBoost(for: snippetID)
            },
            clipboardPreview: cachedClipboard,
            semanticBoostIDs: semanticBoostIDs,
            commandUsageBoost: { CommandUsageStatsStore.shared.rankBoost(for: $0) },
            commandLimit: mode.showsCommands ? 20 : 0,
            snippetLimit: 40,
            // The boost closures below read this panel's own store, not the shared singleton,
            // so the cache has to key on that store's revision or it serves stale rankings.
            boostRevision: store.usageStatsStore.revision,
            boostSource: ObjectIdentifier(store.usageStatsStore),
            clipboardChangeCount: cachedClipboardChangeCount,
            libraryRevision: groupsRevision,
            libraryID: store.searchCacheIdentity,
            routedResult: routedResult
        )

        if selection < 0 || !rows.indices.contains(selection) || !rows[selection].isSelectable {
            selection = PaletteSelection.firstSelectableIndex(
                from: 0, step: 1, count: rows.count, isSelectable: { rows[$0].isSelectable }
            ) ?? -1
        }

        reloadTableDiff(from: previous, to: rows)
        if selection >= 0 {
            tableView.selectRowIndexes(IndexSet(integer: selection), byExtendingSelection: false)
            tableView.scrollRowToVisible(selection)
        } else {
            tableView.deselectAll(nil)
        }

        let selectableCount = rows.filter(\.isSelectable).count
        emptyState.isHidden = selectableCount > 0
        let issue = CommandPaletteCatalog.queryIssue(for: query)
        // P12: `flatMap(\.snippets).count` allocated the whole flattened library — 50 µs at
        // 2,000 snippets, on every keystroke — to produce one integer.
        let totalSnippets = groups.reduce(0) { $0 + $1.snippets.count }
        var offeredAction = EmptyAction.none
        if let issue {
            emptyTitleLabel?.stringValue = loc.s("search.issue.title")
            emptySubtitleLabel?.stringValue = issue.message(loc: loc)
        } else if mode.showsOnlySecrets {
            // In this mode `groups` is already narrowed to secrets, so an empty library and an
            // unmatched query are distinguishable — and they need different answers. The generic
            // palette wording talked about snippets, which is not what the user came here for.
            let prefix: String
            if totalSnippets == 0 {
                prefix = "secrets.search.empty"
                offeredAction = .addSecret
            } else if groups.allSatisfy({ $0.snippets.allSatisfy { !$0.enabled } }) {
                prefix = "secrets.search.disabled"
                offeredAction = .manageSecrets
            } else {
                prefix = "secrets.empty.noMatch"
            }
            emptyTitleLabel?.stringValue = loc.s("\(prefix).title")
            emptySubtitleLabel?.stringValue = loc.s("\(prefix).subtitle")
        } else {
            emptyTitleLabel?.stringValue = loc.s("search.empty.title")
            emptySubtitleLabel?.stringValue = loc.s("search.empty.subtitle")
        }
        applyEmptyAction(selectableCount == 0 ? offeredAction : .none)
        countLabel.stringValue = loc.s("search.count", selectableCount, totalSnippets)
        updateFooterActionsVisibility()
        updatePreviewPane()
        if hasLoadedInitialHits {
            if selectableCount == 0 {
                let title = emptyTitleLabel?.stringValue ?? ""
                let subtitle = emptySubtitleLabel?.stringValue ?? ""
                let emptyAnnouncement = subtitle.isEmpty ? title : "\(title). \(subtitle)"
                announcementCoordinator.announceCoalesced(emptyAnnouncement)
            } else {
                announcementCoordinator.announceCoalesced(
                    VoiceOverAnnouncementCoordinator.resultsCountMessage(selectableCount, localization: loc)
                )
            }
        }
    }

    /// Prefer range reloads over full `reloadData` once the catalogue is large (D3).
    private func reloadTableDiff(from old: [PaletteListRow], to new: [PaletteListRow]) {
        if old.isEmpty || old.count != new.count {
            tableView.reloadData()
            return
        }
        var changed = IndexSet()
        for i in new.indices where !Self.rowsEqual(old[i], new[i]) {
            changed.insert(i)
        }
        if changed.count > new.count / 2 {
            tableView.reloadData()
        } else if !changed.isEmpty {
            tableView.reloadData(forRowIndexes: changed, columnIndexes: IndexSet(integer: 0))
        }
    }

    private var selectedRow: PaletteListRow? {
        guard rows.indices.contains(selection), rows[selection].isSelectable else { return nil }
        return rows[selection]
    }

    private var selectedSnippetHit: SearchHit? {
        guard case .snippet(let hit) = selectedRow else { return nil }
        return hit
    }

    private var selectedSnippet: SnippetModel? {
        selectedSnippetHit?.snippet
    }

    var isActionPopoverOpen: Bool { !actionPopover.isHidden }

    func setPreviewVisible(_ visible: Bool, announce: Bool = true) {
        guard isPreviewVisible != visible else { return }
        isPreviewVisible = visible
        previewDivider.isHidden = !visible
        setViewVisibility(previewPane, isHidden: !visible)
        scrollViewTrailingToRootConstraint?.isActive = !visible
        scrollViewTrailingToDividerConstraint?.isActive = visible
        previewWidthConstraint?.isActive = visible

        applyScaledPanelDimensions(
            using: ThemeEngine.shared.snapshot,
            animate: !DevTypeAccessibility.reduceMotion
        )

        if visible {
            updatePreviewPane()
        } else {
            previewPane.stopSpeechPlayback()
        }
        rebuildKeyViewLoop()
        view.layoutSubtreeIfNeeded()
        if announce {
            announcementCoordinator.announceImmediate(
                loc.s(visible ? "ax.announce.previewShown" : "ax.announce.previewHidden")
            )
        }
    }

    @objc func togglePreviewPane() {
        setPreviewVisible(!isPreviewVisible)
    }

    private func updatePreviewPane() {
        guard isPreviewVisible else { return }
        previewPane.configure(for: selectedRow, loc: loc)
        rebuildKeyViewLoop()
    }

    private func updateFooterActionsVisibility() {
        let hit = selectedSnippetHit
        let hasSnippet = hit != nil
        let copiesRow = mode.copiesSelection || (hit?.isOutOfScope ?? false)
        primaryActionHintLabel?.stringValue = loc.s(copiesRow ? "search.hint.copy" : "search.hint.expand")
        setViewVisibility(actionsButton, isHidden: !hasSnippet)
        if !hasSnippet {
            closeActionPopover(restoreFocus: false)
        }
        rebuildKeyViewLoop()
    }

    private func openActionPopover(for hit: SearchHit) {
        let snippet = hit.snippet
        let actions = InlineSearchPanel.availableActions(
            for: snippet,
            mode: mode,
            isOutOfScope: hit.isOutOfScope
        )
        guard !actions.isEmpty else { return }
        let popoverMode: InlineSearchPanel.Mode = hit.isOutOfScope && !mode.copiesSelection ? .copy : mode
        actionPopover.configure(actions: actions, isPinned: snippet.isPinned, mode: popoverMode, loc: loc)
        actionPopover.isHidden = false
        actionsButton.isPopoverOpen = true
        view.window?.makeFirstResponder(actionPopover)
        if let selected = actionPopover.selectedAction {
            let actionTitle = PaletteActionPopoverView.title(for: selected, isPinned: snippet.isPinned, loc: loc)
            announcementCoordinator.announceImmediate(
                loc.s("ax.announce.actionsOpened", actions.count, actionTitle)
            )
        }
    }

    func closeActionPopover(restoreFocus: Bool) {
        guard !actionPopover.isHidden else { return }
        actionsButton.isPopoverOpen = false
        setViewVisibility(actionPopover, isHidden: true)
        if restoreFocus {
            focusSearch()
            announcementCoordinator.announceImmediate(loc.s("ax.announce.actionsClosed"))
        }
    }

    @objc private func toggleActionPopover() {
        if isActionPopoverOpen {
            closeActionPopover(restoreFocus: true)
        } else if let hit = selectedSnippetHit {
            openActionPopover(for: hit)
        }
    }

    func moveActionPopoverSelection(by delta: Int) {
        if let action = actionPopover.moveSelection(delta: delta) {
            announcementCoordinator.announceImmediate(
                PaletteActionPopoverView.title(
                    for: action,
                    isPinned: selectedSnippet?.isPinned ?? false,
                    loc: loc
                )
            )
        }
    }

    func commitSelectedPopoverAction() {
        if let action = actionPopover.selectedAction {
            commitSnippetAction(action)
        }
    }

    private func commitSnippetAction(_ action: InlineSearchPanel.SnippetAction) {
        guard let hit = selectedSnippetHit else { return }
        guard InlineSearchPanel.availableActions(
            for: hit.snippet,
            mode: mode,
            isOutOfScope: hit.isOutOfScope
        ).contains(action) else { return }
        if action == .readAloud, isPreviewVisible {
            closeActionPopover(restoreFocus: true)
            _ = previewPane.startSpeechPlaybackIfEligible()
            return
        }
        closeActionPopover(restoreFocus: false)
        commit(.snippet(hit.snippet, action: action))
    }

    func moveSelection(by delta: Int) -> Bool {
        if let next = PaletteSelection.next(
            from: selection,
            delta: delta,
            count: rows.count,
            isSelectable: { rows[$0].isSelectable }
        ) {
            selection = next
            PaletteSelection.apply(next, to: tableView, count: rows.count, scroll: true)
            updateFooterActionsVisibility()
            updatePreviewPane()
            if let summary = spokenSelectionSummary(for: rows[next]) {
                announcementCoordinator.announceImmediate(summary)
            }
        }
        return true
    }

    private func spokenSelectionSummary(for row: PaletteListRow) -> String? {
        switch row {
        case .header:
            return nil
        case .command(let hit):
            let triggerText = hit.command.trigger.isEmpty ? "·" : hit.command.trigger
            let base = loc.s(
                "ax.paletteRow.command",
                triggerText,
                loc.s(hit.command.titleKey),
                loc.s(hit.command.section.titleKey)
            )
            if !hit.isEnabled, let reason = hit.disabledReason, !reason.isEmpty {
                return "\(base), \(reason)"
            }
            return base
        case .snippet(let hit):
            let spokenTrigger = hit.effectiveTrigger.isEmpty
                ? loc.s("ax.noTrigger")
                : hit.effectiveTrigger
            let labelKey = hit.snippet.enabled ? "ax.searchRow" : "ax.searchRow.disabled"
            return loc.s(labelKey, spokenTrigger, hit.snippet.displayTitle, hit.groupName)
        }
    }

    func handleKeyboardShortcut(_ shortcut: ModalSheetShortcut) -> Bool {
        switch shortcut {
        case .togglePreview:
            togglePreviewPane()
            return true
        case .toggleActions:
            if isActionPopoverOpen {
                closeActionPopover(restoreFocus: true)
                return true
            }
            if let hit = selectedSnippetHit {
                openActionPopover(for: hit)
                return true
            }
            return false
        case .copyItem:
            guard let hit = selectedSnippetHit,
                  InlineSearchPanel.availableActions(for: hit.snippet, mode: mode, isOutOfScope: hit.isOutOfScope).contains(.copy) else {
                return false
            }
            commitSnippetAction(.copy)
            return true
        case .editItem:
            guard let hit = selectedSnippetHit,
                  InlineSearchPanel.availableActions(for: hit.snippet, mode: mode, isOutOfScope: hit.isOutOfScope).contains(.edit) else {
                return false
            }
            commitSnippetAction(.edit)
            return true
        case .duplicateItem:
            guard let hit = selectedSnippetHit,
                  InlineSearchPanel.availableActions(for: hit.snippet, mode: mode, isOutOfScope: hit.isOutOfScope).contains(.duplicate) else {
                return false
            }
            commitSnippetAction(.duplicate)
            return true
        case .deleteItem:
            guard isActionPopoverOpen,
                  let hit = selectedSnippetHit,
                  InlineSearchPanel.availableActions(for: hit.snippet, mode: mode, isOutOfScope: hit.isOutOfScope).contains(.delete) else {
                return false
            }
            commitSnippetAction(.delete)
            return true
        case .quickPick(let idx):
            guard let pick = pickAtJumpIndex(idx) else { return false }
            commit(pick)
            return true
        default:
            return false
        }
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if isActionPopoverOpen {
            return true
        }
        return ModalSheetKeyboardPolicy.inlineSearchPalette.dispatchPaletteCommand(
            commandSelector,
            in: textView,
            actions: ModalSheetPaletteActions(
                moveSelection: { [weak self] delta in
                    _ = self?.moveSelection(by: delta)
                },
                commit: { [weak self] in
                    self?.expandSelected()
                },
                cancel: { [weak self] in
                    self?.cancel()
                }
            )
        )
    }

    /// Jump index among selectable rows only (headers skipped).
    private func pickAtJumpIndex(_ index: Int) -> InlineSearchPanel.Pick? {
        let selectable = rows.indices.compactMap { pick(at: $0) }
        guard selectable.indices.contains(index) else { return nil }
        return selectable[index]
    }

    private static func rowsEqual(_ a: PaletteListRow, _ b: PaletteListRow) -> Bool {
        a == b
    }

    private func pick(at index: Int) -> InlineSearchPanel.Pick? {
        guard rows.indices.contains(index), rows[index].isSelectable else { return nil }
        switch rows[index] {
        case .command(let hit):
            return .command(hit.command, insertText: hit.insertText)
        case .snippet(let hit):
            let action: InlineSearchPanel.SnippetAction = (mode.copiesSelection || hit.isOutOfScope) ? .copy : .expand
            return .snippet(hit.snippet, action: action)
        case .header:
            return nil
        }
    }

    @objc func expandSelected() {
        guard let pick = pick(at: selection) else {
            // Return with nothing to pick takes the one step on offer, if there is one.
            runEmptyAction()
            return
        }
        commit(pick)
    }

    @objc private func commitClickedRow() {
        closeActionPopover(restoreFocus: false)
        // A click in blank space or a header must never commit the keyboard selection.
        guard let pick = pick(at: tableView.clickedRow) else { return }
        commit(pick)
    }

    private func commit(_ pick: InlineSearchPanel.Pick) {
        // All mouse, Return, and jump-key paths finish this panel exactly once.
        guard !didFinish else { return }
        didFinish = true
        previewPane.stopSpeechPlayback()
        if !isSourceAppAIBlocked, !isSourceFocusSecure {
            lappi.recordOutcome(Self.lappiPicked(pick), query: CommandPaletteCatalog.boundedQuery(searchField.stringValue))
        }
        onPick(pick)
    }

    @objc func cancel() {
        guard !didFinish else { return }
        didFinish = true
        previewPane.stopSpeechPlayback()
        if !isSourceAppAIBlocked, !isSourceFocusSecure {
            lappi.recordOutcome(.cancel, query: CommandPaletteCatalog.boundedQuery(searchField.stringValue))
        }
        onCancel()
    }

    /// Which row the user ended on, for the caller record: the routed row is the synthetic
    /// command `CommandPaletteCatalog.routedHit` builds, recognisable by its id prefix.
    private static func lappiPicked(_ pick: InlineSearchPanel.Pick) -> LappiCallerRecord.Picked {
        switch pick {
        case .snippet:
            return .snippet
        case .command(let command, _):
            return command.id.hasPrefix("routed.") ? .routed : .command
        }
    }

    // MARK: Table

    func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        let snapshot = ThemeEngine.currentSnapshot
        guard rows.indices.contains(row) else { return snapshot.rowHeight(base: 48) }
        switch rows[row] {
        case .header: return snapshot.rowHeight(base: 22)
        case .command, .snippet: return snapshot.rowHeight(base: 48)
        }
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        PaletteSelection.shouldSelect(row: row, count: rows.count) { rows[$0].isSelectable }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard rows.indices.contains(row) else { return nil }
        switch rows[row] {
        case .header(let section):
            let identifier = NSUserInterfaceItemIdentifier("paletteHeader")
            let cell: PaletteHeaderCellView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? PaletteHeaderCellView {
                cell = reused
            } else {
                cell = PaletteHeaderCellView()
                cell.identifier = identifier
            }
            cell.configure(section: section, loc: loc)
            return cell

        case .command(let hit):
            let identifier = NSUserInterfaceItemIdentifier("hitCell")
            let cell: SearchHitCellView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SearchHitCellView {
                cell = reused
            } else {
                cell = SearchHitCellView()
                cell.identifier = identifier
            }
            let jump = jumpNumber(forSelectableRow: row)
            cell.configureCommand(hit, jumpNumber: jump, loc: loc)
            return cell

        case .snippet(let hit):
            let identifier = NSUserInterfaceItemIdentifier("hitCell")
            let cell: SearchHitCellView
            if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SearchHitCellView {
                cell = reused
            } else {
                cell = SearchHitCellView()
                cell.identifier = identifier
            }
            let jump = jumpNumber(forSelectableRow: row)
            cell.configureSnippet(
                with: hit,
                jumpNumber: jump,
                copiesOnReturn: mode.copiesSelection || hit.isOutOfScope
            )
            return cell
        }
    }

    private func jumpNumber(forSelectableRow row: Int) -> Int? {
        var index = 0
        for i in 0..<rows.count {
            guard rows[i].isSelectable else { continue }
            if i == row {
                return index < 9 ? index + 1 : nil
            }
            index += 1
        }
        return nil
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = tableView.selectedRow
        if row >= 0, rows.indices.contains(row), rows[row].isSelectable {
            if selection != row {
                closeActionPopover(restoreFocus: false)
            }
            selection = row
        }
        updateFooterActionsVisibility()
        updatePreviewPane()
    }
}

// MARK: - Footer actions trigger

private final class PaletteFooterActionsButton: NSButton {
    private let titleLabel: NSTextField
    private let shortcutLabel: NSTextField
    private let focusRing = DevTypeFocusRing()
    var isPopoverOpen = false {
        didSet {
            setAccessibilityExpanded(isPopoverOpen)
            applyColors()
        }
    }

    init(title: String, target: AnyObject?, action: Selector) {
        titleLabel = DevTypeTheme.makeLabel(title, style: .micro, weight: .semibold, color: DevTypeTheme.accentBright)
        shortcutLabel = DevTypeTheme.makeLabel("⌘K", style: .tiny, weight: .semibold, family: .monospaced, color: DevTypeTheme.accentBright.withAlphaComponent(0.90))
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        self.title = ""
        bezelStyle = .regularSquare
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 7
        layer?.borderWidth = 1

        let stack = NSStackView(views: [titleLabel, shortcutLabel])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 5
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3)
        ])

        titleLabel.dtSetAccessibilityElement(false)
        shortcutLabel.dtSetAccessibilityElement(false)
        setAccessibilityRole(.button)
        setAccessibilityLabel("\(title) ⌘K")
        setAccessibilityExpanded(false)
        applyColors()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 7, policy: focusRing)
    }

    private func applyColors() {
        let fillAlpha: CGFloat = isPopoverOpen ? 0.26 : 0.14
        let borderAlpha: CGFloat = isPopoverOpen ? 0.48 : 0.28
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(fillAlpha).cgColor
            layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(borderAlpha).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}

// MARK: - Anchored action popover

private final class PaletteActionPopoverView: NSView {
    private let onSelect: (InlineSearchPanel.SnippetAction) -> Void
    private let surfaceContainer: AdaptivePanelContainer
    private let stackView = NSStackView()
    private var rowViews: [PaletteActionRowView] = []
    private var actions: [InlineSearchPanel.SnippetAction] = []
    private var selectedIndex = 0

    override var acceptsFirstResponder: Bool { true }

    var selectedAction: InlineSearchPanel.SnippetAction? {
        guard actions.indices.contains(selectedIndex) else { return nil }
        return actions[selectedIndex]
    }

    init(onSelect: @escaping (InlineSearchPanel.SnippetAction) -> Void) {
        self.onSelect = onSelect
        self.surfaceContainer = AdaptivePanelContainer(
            cornerRadius: 12,
            material: .popover,
            blendingMode: .withinWindow,
            translucentOverlayProvider: { DevTypeTheme.cardBackgroundSolid.withAlphaComponent(0.90) },
            borderColorProvider: { snapshot in
                snapshot.increaseContrast ? DevTypeTheme.contrastOverlay(0.45) : DevTypeTheme.contrastOverlay(0.20)
            }
        )
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.shadowColor = NSColor.black.cgColor
        layer?.shadowOpacity = 0.35
        layer?.shadowRadius = 14
        layer?.shadowOffset = NSSize(width: 0, height: -4)

        surfaceContainer.translatesAutoresizingMaskIntoConstraints = false
        addSubview(surfaceContainer)

        stackView.orientation = .vertical
        stackView.alignment = .leading
        stackView.spacing = 2
        stackView.translatesAutoresizingMaskIntoConstraints = false
        surfaceContainer.contentView.addSubview(stackView)

        NSLayoutConstraint.activate([
            surfaceContainer.leadingAnchor.constraint(equalTo: leadingAnchor),
            surfaceContainer.trailingAnchor.constraint(equalTo: trailingAnchor),
            surfaceContainer.topAnchor.constraint(equalTo: topAnchor),
            surfaceContainer.bottomAnchor.constraint(equalTo: bottomAnchor),

            stackView.leadingAnchor.constraint(equalTo: surfaceContainer.contentView.leadingAnchor, constant: 6),
            stackView.trailingAnchor.constraint(equalTo: surfaceContainer.contentView.trailingAnchor, constant: -6),
            stackView.topAnchor.constraint(equalTo: surfaceContainer.contentView.topAnchor, constant: 6),
            stackView.bottomAnchor.constraint(equalTo: surfaceContainer.contentView.bottomAnchor, constant: -6)
        ])

        dtSetAccessibilityElement(true)
        setAccessibilityRole(.menu)
        setAccessibilityLabel(LocalizationManager.shared.s("search.hint.actions"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(
        actions: [InlineSearchPanel.SnippetAction],
        isPinned: Bool,
        mode: InlineSearchPanel.Mode,
        loc: LocalizationManager
    ) {
        self.actions = actions
        self.selectedIndex = 0
        setAccessibilityLabel(loc.s("search.hint.actions"))

        for subview in stackView.arrangedSubviews {
            stackView.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowViews.removeAll()

        for (index, action) in actions.enumerated() {
            if action == .delete && index > 0 {
                let divider = DevTypeTheme.makeHairline()
                stackView.addArrangedSubview(divider)
                NSLayoutConstraint.activate([
                    divider.widthAnchor.constraint(equalTo: stackView.widthAnchor)
                ])
            }
            let row = PaletteActionRowView(
                action: action,
                title: Self.title(for: action, isPinned: isPinned, loc: loc),
                symbol: Self.symbol(for: action, isPinned: isPinned),
                shortcut: Self.shortcut(for: action, mode: mode),
                isDestructive: action == .delete,
                onClick: { [weak self] in self?.onSelect(action) },
                onHover: { [weak self] in self?.setSelectedIndex(index) }
            )
            stackView.addArrangedSubview(row)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalTo: stackView.widthAnchor)
            ])
            rowViews.append(row)
        }
        updateRowSelection()
    }

    @discardableResult
    func moveSelection(delta: Int) -> InlineSearchPanel.SnippetAction? {
        guard !actions.isEmpty else { return nil }
        let next = max(0, min(actions.count - 1, selectedIndex + delta))
        guard setSelectedIndex(next) else { return nil }
        return actions[next]
    }

    @discardableResult
    private func setSelectedIndex(_ index: Int) -> Bool {
        guard actions.indices.contains(index), selectedIndex != index else { return false }
        selectedIndex = index
        updateRowSelection()
        return true
    }

    private func updateRowSelection() {
        for (index, row) in rowViews.enumerated() {
            row.isRowSelected = (index == selectedIndex)
        }
    }

    static func title(
        for action: InlineSearchPanel.SnippetAction,
        isPinned: Bool = false,
        loc: LocalizationManager
    ) -> String {
        switch action {
        case .expand: return loc.s("palette.action.run")
        case .copy: return loc.s("palette.action.copy")
        case .readAloud: return loc.s("palette.action.readAloud")
        case .togglePin: return loc.s(isPinned ? "palette.action.unpin" : "palette.action.pin")
        case .edit: return loc.s("palette.action.edit")
        case .duplicate: return loc.s("palette.action.duplicate")
        case .delete: return loc.s("palette.action.delete")
        }
    }

    private static func symbol(for action: InlineSearchPanel.SnippetAction, isPinned: Bool) -> String {
        switch action {
        case .expand: return "play.fill"
        case .copy: return "doc.on.doc"
        case .readAloud: return "speaker.wave.2"
        case .togglePin: return isPinned ? "pin.slash" : "pin"
        case .edit: return "pencil"
        case .duplicate: return "plus.square.on.square"
        case .delete: return "trash"
        }
    }

    private static func shortcut(for action: InlineSearchPanel.SnippetAction, mode: InlineSearchPanel.Mode) -> String {
        switch action {
        case .expand: return "↩"
        case .copy: return mode.copiesSelection ? "↩" : "⌘↩"
        case .readAloud: return ""
        case .togglePin: return ""
        case .edit: return "⌘E"
        case .duplicate: return "⌘D"
        case .delete: return "⌘⌫"
        }
    }
}

private final class PaletteActionRowView: NSButton, ThemeReactive {
    private let iconView = NSImageView()
    private let label: NSTextField
    private let keyCap: KeyCapView
    private let symbolName: String
    private let isDestructive: Bool
    private let onClick: () -> Void
    private let onHover: () -> Void
    private var hoverArea: NSTrackingArea?
    private let focusRing = DevTypeFocusRing()
    private var minHeightConstraint: NSLayoutConstraint?

    var isRowSelected = false {
        didSet {
            setAccessibilitySelected(isRowSelected)
            applyColors()
        }
    }

    init(
        action: InlineSearchPanel.SnippetAction,
        title: String,
        symbol: String,
        shortcut: String,
        isDestructive: Bool,
        onClick: @escaping () -> Void,
        onHover: @escaping () -> Void
    ) {
        _ = action
        self.symbolName = symbol
        self.isDestructive = isDestructive
        self.onClick = onClick
        self.onHover = onHover
        self.label = DevTypeTheme.makeLabel(title, style: .callout, weight: .medium, color: DevTypeTheme.textPrimary)
        self.keyCap = KeyCapView(shortcut)
        super.init(frame: .zero)
        keyCap.isHidden = shortcut.isEmpty

        isBordered = false
        self.title = ""
        bezelStyle = .regularSquare
        target = self
        self.action = #selector(rowClicked)
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = 7
        layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.dtSetAccessibilityElement(false)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingTail
        label.dtSetAccessibilityElement(false)

        addSubview(iconView)
        addSubview(label)
        addSubview(keyCap)

        let minHeight = heightAnchor.constraint(greaterThanOrEqualToConstant: 30)
        minHeightConstraint = minHeight

        NSLayoutConstraint.activate([
            minHeight,

            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 15),
            iconView.heightAnchor.constraint(equalToConstant: 15),

            label.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 5),
            label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -5),
            label.trailingAnchor.constraint(lessThanOrEqualTo: keyCap.leadingAnchor, constant: -8),

            keyCap.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            keyCap.centerYAnchor.constraint(equalTo: centerYAnchor),
            keyCap.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 4),
            keyCap.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -4)
        ])

        setAccessibilityRole(.menuItem)
        setAccessibilityLabel("\(title) \(shortcut)")
        setAccessibilitySelected(false)
        ThemeEngine.shared.register(self)
        applyColors()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        minHeightConstraint?.constant = snapshot.scaled(30)
        invalidateIntrinsicContentSize()
        needsLayout = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @objc private func rowClicked() {
        onClick()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        onHover()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyColors()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 7, policy: focusRing)
    }

    private func applyColors() {
        let iconColor: NSColor
        let textColor: NSColor
        if isDestructive {
            iconColor = DevTypeTheme.accentBright
            textColor = DevTypeTheme.accentBright
        } else if isRowSelected {
            iconColor = DevTypeTheme.accent
            textColor = DevTypeTheme.textPrimary
        } else {
            iconColor = DevTypeTheme.textSecondary
            textColor = DevTypeTheme.textPrimary
        }
        iconView.image = DevTypeTheme.tintedSymbol(symbolName, size: 12.5, weight: .medium, color: iconColor)
        label.textColor = textColor

        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            if isRowSelected {
                layer?.backgroundColor = DevTypeTheme.accent.withAlphaComponent(0.18).cgColor
                layer?.borderColor = DevTypeTheme.accent.withAlphaComponent(0.32).cgColor
            } else {
                layer?.backgroundColor = NSColor.clear.cgColor
                layer?.borderColor = NSColor.clear.cgColor
            }
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}
