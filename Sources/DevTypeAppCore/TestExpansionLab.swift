import AppKit
import ExpanderEngine

/// In-app inject lab: focuses a controlled NSTextView and runs the real inject pipeline.
/// Proves AX (and optional HID) delivery without requiring Notes/TextEdit.
enum TestExpansionLab {
    static let windowSize = NSSize(width: 560, height: 490)

    private static let presenter = ModalSheetPresenter(context: "TestExpansionLab")

    static var isOpen: Bool { presenter.isOpen }

    static func dismiss() {
        presenter.dismiss()
    }

    /// Presents a sheet (or panel) with a lab field, injects a live starter snippet from `SnippetStore`, and reports the outcome.
    static func run(
        from hostWindow: NSWindow?,
        checklistStore: OnboardingChecklistStore = .shared,
        inSetup: Bool = false
    ) {
        if presenter.isOpen { return }
        // §6.1: this file had zero `loc.s` calls — 308 lines of English shown to
        // a user who may not have got the app working yet.
        let loc = LocalizationManager.shared
        let snippets = SnippetStore.shared.loadSnippets()
        let snippet = StarterTriggers.preferredLabSnippet(
            from: snippets,
            defaults: SnippetStore.shared.defaultSnippets()
        )
        let resolved = MacroRenderer.expand(content: snippet.replacementText,
                                            lookup: NestedSnippetResolver(snippets: snippets).lookup)
        if let failure = resolved.failure {
            presentResult(hostWindow: hostWindow, title: loc.s("lab.refused.title"), body: failure.message, style: .warning)
            return
        }
        guard !resolved.needsFillIn else {
            presentResult(
                hostWindow: hostWindow,
                title: loc.s("lab.refused.title"),
                body: loc.s("lab.refused.fillIn"),
                style: .warning
            )
            return
        }
        let snapshot = PermissionProbe().snapshot()
        let shellLike = AXContextChecker.shared.isFrontmostShellLikeContext(focus: .live)
        let plan = InjectionPlanner().plan(
            snapshot: snapshot,
            isTerminal: shellLike,
            needsCursorHID: InjectionPlanner.needsCursorHID(
                cursorOffset: resolved.cursorOffset,
                totalUTF16Length: resolved.text.utf16.count
            ),
            isMultiLine: resolved.text.contains(where: \.isNewline)
        )
        let planLabel: String
        switch plan {
        case .axPlusHID: planLabel = loc.s("lab.plan.axhid")
        case .axOnly: planLabel = loc.s("lab.plan.axonly")
        case .refuse(let reason): planLabel = loc.s("lab.plan.refused", reason)
        }

        if case .refuse(let reason) = plan {
            let yes = loc.s("lab.yes")
            let no = loc.s("lab.no")
            presentResult(
                hostWindow: hostWindow,
                title: loc.s("lab.refused.title"),
                body: loc.s(
                    "lab.refused.body",
                    snippet.triggerKeyword,
                    planLabel,
                    reason,
                    snapshot.canListenTap ? yes : no,
                    snapshot.canUseAX ? yes : no,
                    snapshot.canPostEvents ? yes : no,
                    EventTapEngine.shared.isTapRunning
                        ? loc.s("lab.tap.running")
                        : loc.s("lab.tap.stopped")
                ),
                style: .warning
            )
            DevTypeLog.inject.notice(
                "[Inject] Test Expansion lab refused plan=\(planLabel, privacy: .public)"
            )
            return
        }

        let session = TestExpansionLabSession(
            snippet: snippet,
            prepared: resolved,
            plan: plan,
            planLabel: planLabel,
            checklistStore: checklistStore,
            inSetup: inSetup,
            onDismiss: {
                presenter.dismiss()
            }
        )
        presentSession(session, from: hostWindow)
    }

    @discardableResult
    static func presentSession(
        _ session: TestExpansionLabSession,
        from hostWindow: NSWindow?,
        autoInject: Bool = true
    ) -> Bool {
        if presenter.isOpen { return false }
        let window = session.makeWindow()
        let presented = presenter.present(
            window: window,
            controller: session,
            from: hostWindow,
            teardown: { [weak session] in
                session?.cleanup()
            },
            initialFocus: {
                session.focusTextView()
            }
        )
        if presented, autoInject {
            session.scheduleInjection()
        }
        return presented
    }

    /// Evaluates whether the lab text view received the exact expected expansion with a confirmed
    /// terminal outcome, recording live expansion completion in `OnboardingChecklistStore` on success.
    @discardableResult
    static func evaluateInjectionResult(
        actual: String,
        expected: String,
        outcome: PermissionCoordinator.InjectOutcome,
        checklistStore: OnboardingChecklistStore,
        inSetup: Bool
    ) -> Bool {
        // The lab controls the whole field, so accepting a suffix or substring could report a
        // false positive after a partial or duplicated delivery. Require both exact text and a
        // confirmed terminal outcome; posted-but-unverified is evidence, not proof.
        let matched = actual == expected && outcome.isConfirmedSuccess
        if matched {
            checklistStore.markLiveExpansionCompleted(inSetup: inSetup)
        }
        return matched
    }

    private static func presentResult(
        hostWindow: NSWindow?,
        title: String,
        body: String,
        style: NSAlert.Style
    ) {
        // §4.8: routed through the shared helper.
        if style == .informational {
            DevTypeAlert.info(title: title, message: body, window: hostWindow)
        } else {
            DevTypeAlert.warn(title: title, message: body, window: hostWindow)
        }
    }
}

/// Owns the lab sheet window, key-view loop, audit rows, and result evaluation.
final class TestExpansionLabSession: NSObject {
    private let snippet: SnippetModel
    private let prepared: MacroExpansionResult
    private var expected: String { prepared.text }
    private let plan: InjectionPlan
    private let planLabel: String
    private let checklistStore: OnboardingChecklistStore
    private let inSetup: Bool
    private let loc: LocalizationManager
    private let onDismiss: () -> Void
    private let announcement: (String) -> Void

    private(set) weak var window: ModalSheetWindow?
    private(set) var textView: FormMultilineTextView?
    private(set) var statusLabel: NSTextField?
    private(set) var closeButton: CapsuleButton?
    private(set) var auditRows: [NSView] = []
    private weak var auditOutcomeRow: NSView?
    private weak var auditOutcomeTitleLabel: NSTextField?
    private weak var auditOutcomePill: PillBadgeView?
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    private var isDismissed = false

    init(
        snippet: SnippetModel,
        prepared: MacroExpansionResult,
        plan: InjectionPlan,
        planLabel: String,
        checklistStore: OnboardingChecklistStore = .shared,
        inSetup: Bool = false,
        loc: LocalizationManager = .shared,
        announcement: @escaping (String) -> Void = DevTypeAccessibility.announce,
        onDismiss: @escaping () -> Void = { TestExpansionLab.dismiss() }
    ) {
        self.snippet = snippet
        self.prepared = prepared
        self.plan = plan
        self.planLabel = planLabel
        self.checklistStore = checklistStore
        self.inSetup = inSetup
        self.loc = loc
        self.announcement = announcement
        self.onDismiss = onDismiss
        super.init()
    }

    func makeWindow() -> ModalSheetWindow {
        let window = ModalSheetWindow(
            contentRect: NSRect(origin: .zero, size: TestExpansionLab.windowSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.keyboardPolicy = .form
        window.isReleasedWhenClosed = false
        DevTypeTheme.styleWindow(window, title: loc.s("window.lab"))
        self.window = window

        let container = ThemedSurfaceView(
            frame: NSRect(origin: .zero, size: TestExpansionLab.windowSize),
            background: { DevTypeTheme.windowBackground }
        )

        let badge = IconBadgeView(symbol: "bolt.fill", tint: DevTypeTheme.accent, size: 30, pointSize: 13)
        badge.translatesAutoresizingMaskIntoConstraints = false

        let caption = NSTextField(wrappingLabelWithString: loc.s("lab.caption", planLabel))
        caption.dtBindFont(style: .caption2)
        caption.textColor = DevTypeTheme.textSecondary
        caption.translatesAutoresizingMaskIntoConstraints = false
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let editorBlock = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackgroundStrong },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        editorBlock.translatesAutoresizingMaskIntoConstraints = false

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let textView = FormMultilineTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.dtBindFont(style: .body, family: .monospaced)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.insertionPointColor = DevTypeTheme.accentBright
        textView.string = ""
        textView.textContainerInset = NSSize(width: 6, height: 6)
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: scroll.contentSize.width,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        scroll.documentView = textView
        self.textView = textView

        editorBlock.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: editorBlock.topAnchor, constant: 4),
            scroll.leadingAnchor.constraint(equalTo: editorBlock.leadingAnchor, constant: 4),
            scroll.trailingAnchor.constraint(equalTo: editorBlock.trailingAnchor, constant: -4),
            scroll.bottomAnchor.constraint(equalTo: editorBlock.bottomAnchor, constant: -4)
        ])

        // MARK: - Audit Checklist Card
        let auditCard = makeAuditCard(editable: textView.isEditable)
        auditCard.translatesAutoresizingMaskIntoConstraints = false

        let statusLabel = NSTextField(labelWithString: loc.s("lab.focusing"))
        statusLabel.dtBindFont(style: .caption2, weight: .medium)
        statusLabel.textColor = DevTypeTheme.accentBright
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.translatesAutoresizingMaskIntoConstraints = false
        self.statusLabel = statusLabel

        textView.setAccessibilityLabel(loc.s("lab.caption", planLabel))
        statusLabel.setAccessibilityLabel(loc.s("window.lab"))

        let closeButton = CapsuleButton(
            title: loc.s("common.close"),
            style: .secondary,
            target: self,
            action: #selector(close)
        )
        closeButton.keyEquivalent = "\u{1b}"
        self.closeButton = closeButton

        container.addSubview(badge)
        container.addSubview(caption)
        container.addSubview(editorBlock)
        container.addSubview(auditCard)
        container.addSubview(statusLabel)
        container.addSubview(closeButton)
        window.contentView = container
        // Titled but not resizable, and the caption quotes the snippet's plan label — hold it.
        window.dtLockContentSize(container.frame.size)
        window.cancelHandler = { [weak self] in
            self?.close()
        }

        let editorMinHeight = editorBlock.heightAnchor.constraint(greaterThanOrEqualToConstant: 72)
        editorMinHeight.priority = NSLayoutConstraint.Priority(999)

        NSLayoutConstraint.activate([
            badge.topAnchor.constraint(equalTo: container.topAnchor, constant: 28),
            badge.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),

            caption.topAnchor.constraint(greaterThanOrEqualTo: container.topAnchor, constant: 24),
            caption.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            caption.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            caption.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            editorBlock.topAnchor.constraint(greaterThanOrEqualTo: badge.bottomAnchor, constant: 12),
            editorBlock.topAnchor.constraint(greaterThanOrEqualTo: caption.bottomAnchor, constant: 12),
            editorBlock.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            editorBlock.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            editorMinHeight,

            auditCard.topAnchor.constraint(equalTo: editorBlock.bottomAnchor, constant: 12),
            auditCard.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            auditCard.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),

            statusLabel.topAnchor.constraint(greaterThanOrEqualTo: auditCard.bottomAnchor, constant: 12),
            statusLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 18),
            statusLabel.trailingAnchor.constraint(lessThanOrEqualTo: closeButton.leadingAnchor, constant: -12),
            statusLabel.centerYAnchor.constraint(equalTo: closeButton.centerYAnchor),

            closeButton.topAnchor.constraint(equalTo: auditCard.bottomAnchor, constant: 12),
            closeButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -18),
            closeButton.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -16)
        ])

        rebuildKeyViewLoop(in: window)
        return window
    }

    @discardableResult
    func rebuildKeyViewLoop(in targetWindow: NSWindow? = nil) -> [NSView] {
        let activeWindow = targetWindow ?? window
        let editorSection: [NSView] = [textView].compactMap { $0 }
        let footerSection: [NSView] = [closeButton].compactMap { $0 }
        return keyViewLoopCoordinator.update(
            sections: [editorSection, footerSection],
            in: activeWindow,
            preferredInitialFirstResponder: textView
        )
    }

    func focusTextView() {
        guard let window, let textView else { return }
        window.makeFirstResponder(textView)
    }

    func scheduleInjection() {
        // Focus lab field, then inject with eraseCount=0 (empty field).
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.isDismissed, let window = self.window, let textView = self.textView else {
                return
            }
            WindowOrdering.makeKeyAndOrderFront(window, context: "TestExpansionLab")
            window.makeFirstResponder(textView)
            textView.window?.makeFirstResponder(textView)
            self.statusLabel?.stringValue = self.loc.s("lab.injecting")

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, !self.isDismissed else { return }
                TextInjectionPipeline.shared.inject(
                    snippet: self.snippet,
                    triggerLength: 0,
                    swallowed: .notSwallowed,
                    clipboardOverride: nil,
                    lastEventCharacterCount: 0,
                    plan: self.plan,
                    preResolvedText: self.prepared.text,
                    preResolvedCursorOffset: self.prepared.cursorOffset,
                    trailingKeys: self.prepared.trailingKeys,
                    completion: { [weak self] outcome in
                        DispatchQueue.main.async {
                            self?.evaluateResult(outcome: outcome)
                        }
                    }
                )
            }
        }
    }

    private func makeAuditCard(editable: Bool) -> NSView {
        let card = ThemedSurfaceView(
            background: { DevTypeTheme.cardBackground },
            border: { NSColor.separatorColor },
            borderWidth: 1,
            cornerRadius: 8
        )

        let headerLabel = DevTypeTheme.makeLabel(
            loc.s("lab.audit.title"),
            style: .footnote, weight: .semibold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let snapshot = PermissionProbe().snapshot()
        let isSecure = SecureInputMonitor.shared.checkLockStatus().isLocked
        let lastOutcome = PermissionCoordinator.shared.lastRecordedInjectOutcome

        let row1 = makeAuditRow(
            title: loc.s("lab.audit.range"),
            status: snapshot.canUseAX ? loc.s("lab.yes") : loc.s("lab.no"),
            tint: snapshot.canUseAX ? DevTypeTheme.statusGreen : DevTypeTheme.accent
        )
        let row2 = makeAuditRow(
            title: loc.s("lab.audit.secure"),
            status: isSecure ? loc.s("home.status.secureInput") : loc.s("lab.secure.inactive"),
            tint: isSecure ? DevTypeTheme.statusOrange : DevTypeTheme.statusGreen
        )
        let row3 = makeAuditRow(
            title: loc.s("lab.audit.event"),
            status: snapshot.canPostEvents ? loc.s("lab.yes") : loc.s("lab.no"),
            tint: snapshot.canPostEvents ? DevTypeTheme.statusGreen : DevTypeTheme.accent
        )
        let row4 = makeAuditRow(
            title: loc.s("lab.audit.editable"),
            status: editable ? loc.s("lab.status.editable") : loc.s("lab.no"),
            tint: editable ? DevTypeTheme.statusGreen : DevTypeTheme.accent
        )
        let row5 = makeAuditRow(
            title: String(format: loc.s("lab.audit.path"), planLabel),
            status: loc.s("lab.status.selected"),
            tint: DevTypeTheme.statusBlue
        )
        let row6 = makeAuditRow(
            title: String(format: loc.s("lab.audit.lastOutcome"), outcomeString(lastOutcome)),
            status: outcomeString(lastOutcome),
            tint: lastOutcome?.isConfirmedSuccess == true
                ? DevTypeTheme.statusGreen
                : DevTypeTheme.statusOrange,
            capture: { [weak self] row, label, pill in
                self?.auditOutcomeRow = row
                self?.auditOutcomeTitleLabel = label
                self?.auditOutcomePill = pill
            }
        )

        let rows = [row1, row2, row3, row4, row5, row6]
        auditRows = rows

        let grid = NSStackView(views: rows)
        grid.orientation = .vertical
        grid.spacing = 6
        grid.alignment = .leading
        grid.translatesAutoresizingMaskIntoConstraints = false

        card.addSubview(headerLabel)
        card.addSubview(grid)

        var constraints: [NSLayoutConstraint] = [
            headerLabel.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            headerLabel.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),

            grid.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 8),
            grid.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            grid.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            grid.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ]
        for row in rows {
            constraints.append(row.widthAnchor.constraint(equalTo: grid.widthAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        return card
    }

    private func makeAuditRow(
        title: String,
        status: String,
        tint: NSColor,
        capture: ((NSView, NSTextField, PillBadgeView) -> Void)? = nil
    ) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let lbl = DevTypeTheme.makeLabel(title, style: .caption2, color: DevTypeTheme.textSecondary)
        lbl.translatesAutoresizingMaskIntoConstraints = false
        lbl.lineBreakMode = .byTruncatingTail
        lbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let pill = PillBadgeView(text: status, tint: tint)
        pill.translatesAutoresizingMaskIntoConstraints = false

        row.addSubview(lbl)
        row.addSubview(pill)

        NSLayoutConstraint.activate([
            lbl.leadingAnchor.constraint(equalTo: row.leadingAnchor),
            lbl.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            lbl.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 2),
            lbl.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -2),

            pill.trailingAnchor.constraint(equalTo: row.trailingAnchor),
            pill.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            pill.topAnchor.constraint(greaterThanOrEqualTo: row.topAnchor, constant: 2),
            pill.bottomAnchor.constraint(lessThanOrEqualTo: row.bottomAnchor, constant: -2),
            pill.leadingAnchor.constraint(greaterThanOrEqualTo: lbl.trailingAnchor, constant: 8),

            row.heightAnchor.constraint(greaterThanOrEqualToConstant: 20)
        ])

        row.dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .row, label: title, value: status))
        capture?(row, lbl, pill)

        return row
    }

    private func outcomeString(_ outcome: PermissionCoordinator.InjectOutcome?) -> String {
        switch outcome {
        case .succeeded: return loc.s("lab.outcome.succeeded")
        case .postedUnverified: return loc.s("lab.outcome.posted")
        case .degradedAXOnly: return loc.s("lab.outcome.degraded")
        case .failedSilent: return loc.s("lab.outcome.failed")
        case .refused(let reason): return loc.s("lab.outcome.refused", reason)
        case .none: return loc.s("lab.outcome.unknown")
        }
    }

    func evaluateResult(outcome: PermissionCoordinator.InjectOutcome) {
        guard !isDismissed, let textView, let statusLabel else { return }
        let actual = textView.string
        let outcomeLabel = outcomeString(outcome)
        refreshAuditOutcome(outcome)

        let matched = TestExpansionLab.evaluateInjectionResult(
            actual: actual,
            expected: expected,
            outcome: outcome,
            checklistStore: checklistStore,
            inSetup: inSetup
        )

        if matched {
            let message = loc.s("lab.ok", outcomeLabel)
            statusLabel.stringValue = message
            statusLabel.textColor = DevTypeTheme.greenStatus
            announcement(message)
            DevTypeLog.inject.info(
                "[Inject] Test Expansion lab OK plan=\(self.planLabel, privacy: .public) outcome=\(outcomeLabel, privacy: .public)"
            )
        } else {
            let message = loc.s("lab.mismatch", outcomeLabel)
            statusLabel.stringValue = message
            statusLabel.textColor = DevTypeTheme.redBright
            announcement(message)
            DevTypeLog.inject.error(
                "[Inject] Test Expansion lab MISMATCH plan=\(self.planLabel, privacy: .public) outcome=\(outcomeLabel, privacy: .public) actualLen=\(actual.count, privacy: .public)"
            )
        }
    }

    private func refreshAuditOutcome(_ outcome: PermissionCoordinator.InjectOutcome) {
        let label = outcomeString(outcome)
        auditOutcomeTitleLabel?.stringValue = loc.s("lab.audit.lastOutcome", label)
        auditOutcomePill?.update(
            text: label,
            tint: outcome.isConfirmedSuccess ? DevTypeTheme.statusGreen : DevTypeTheme.statusOrange
        )
        auditOutcomeRow?.setAccessibilityLabel(loc.s("lab.audit.lastOutcome", label))
        auditOutcomeRow?.setAccessibilityValue(label)
    }

    func cleanup() {
        isDismissed = true
        window = nil
        textView = nil
        statusLabel = nil
        closeButton = nil
        auditRows = []
    }

    @objc func close() {
        guard !isDismissed else { return }
        onDismiss()
    }
}
