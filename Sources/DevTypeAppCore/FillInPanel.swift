import AppKit
import ExpanderEngine

private final class FillInKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    /// Wired by the controller so ⌘Return submits even while a multi-line
    /// `.area` editor holds focus.
    var submitHandler: (() -> Void)?

    /// Return/Enter routing, resolved at the panel so view order doesn't matter:
    /// a focused multi-line text view gets the newline *before* the Insert button's
    /// "\r" key equivalent can swallow it, ⌘Return submits from anywhere, and
    /// single-line fields (field editors) keep their Return → Insert path.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.type == .keyDown, event.keyCode == 36 || event.keyCode == 76 {
            let significant = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if significant == .command, let submitHandler {
                submitHandler()
                return true
            }
            if significant.isEmpty,
               let textView = firstResponder as? NSTextView,
               !textView.isFieldEditor,
               textView.isEditable {
                guard !textView.hasMarkedText() else { return false }
                textView.insertNewline(nil)
                return true
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

private final class PanelLifecycleWatcher: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    private let onResignKey: () -> Void
    private let onBecomeKey: () -> Void

    init(
        onClose: @escaping () -> Void,
        onResignKey: @escaping () -> Void,
        onBecomeKey: @escaping () -> Void
    ) {
        self.onClose = onClose
        self.onResignKey = onResignKey
        self.onBecomeKey = onBecomeKey
    }

    func windowWillClose(_ notification: Notification) { onClose() }
    func windowDidResignKey(_ notification: Notification) { onResignKey() }
    func windowDidBecomeKey(_ notification: Notification) { onBecomeKey() }
}

/// Floating glass panel that collects fill-in values before an expansion completes.
enum FillInPanel {
    private static var closeWatcher: PanelLifecycleWatcher?
    /// Single-instance state. Two stacked forms would each hold a matching
    /// suspension and silently disable expansion app-wide until both were dealt
    /// with — and pixel-identical centered forms make the stack invisible.
    private static var activePanel: NSPanel?
    private static var activeController: FillInFormController?
    private static var activeFinish: (([Int: String]?) -> Void)?
    private static var activeSuspension: EventTapEngine.MatchingSuspension?
    private static let dismissWatchers = PanelDismissWatchers()

    @discardableResult
    static func present(
        title: String,
        fields: [FillField],
        loc: LocalizationManager = .shared,
        completion: @escaping ([Int: String]?) -> Void
    ) -> NSPanel {
        // A second fill-in request cancels the pending form instead of stacking:
        // finishing with nil releases its suspension and re-injects the old trigger.
        activeFinish?(nil)

        activeSuspension = EventTapEngine.shared.suspendMatching(reason: "FillInPanel")

        let panel = FillInKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(panel)
        panel.becomesKeyOnlyIfNeeded = false

        var finished = false
        let finish: ([Int: String]?) -> Void = { values in
            guard !finished else { return }
            finished = true
            // Clear the retained watcher slot first: `panel.close()` below fires
            // `windowWillClose` synchronously, re-entering through the watcher, and
            // leaving the slot set would pin the last form's whole view hierarchy
            // until the next presentation. Every close path funnels through here —
            // submit, cancel, outside-dismissal, replacement, and the watcher itself.
            closeWatcher = nil
            releaseSuspensionIfHeld()
            if activePanel === panel {
                activePanel = nil
                activeController = nil
                activeFinish = nil
            }
            removeDismissWatchers()
            panel.close()
            completion(values)
        }

        let watcher = PanelLifecycleWatcher(
            onClose: { finish(nil) },
            onResignKey: { handleResignKey(for: panel) },
            onBecomeKey: { handleBecomeKey(for: panel) }
        )
        closeWatcher = watcher
        panel.delegate = watcher

        let controller = FillInFormController(
            title: title.isEmpty ? loc.s("fillin.title") : title,
            fields: fields,
            loc: loc,
            onSubmit: { finish($0) },
            onCancel: { finish(nil) }
        )
        panel.submitHandler = { [weak controller] in controller?.submitFromKeyboard() }
        panel.contentView = controller.view
        panel.setContentSize(controller.preferredSize)
        // Fixed for the life of the form: a snippet-authored title or field name must truncate
        // inside the panel, never push the Insert / Cancel buttons off it. See `dtLockContentSize`.
        panel.dtLockContentSize(controller.preferredSize)
        panel.initialFirstResponder = controller.firstControl
        panel.center()

        activePanel = panel
        activeController = controller
        activeFinish = finish

        NSApp.activate(ignoringOtherApps: true)
        WindowOrdering.makeKeyAndOrderFront(panel, context: "FillIn")
        controller.focusFirstField()

        installDismissWatchers(for: panel)
        return panel
    }

    // MARK: - Dismissal on outside interaction

    /// An untouched form dismisses immediately on outside click or key loss so
    /// accidental triggers never get in the way. Once the user has edited any
    /// field, the form stays open to preserve their work and releases matching
    /// suspension until the panel becomes key again.
    private static func installDismissWatchers(for panel: NSPanel) {
        dismissWatchers.install(
            for: panel,
            isStillCurrent: { activePanel === panel },
            dismiss: dismissFromOutsideInteraction
        )
    }

    private static func removeDismissWatchers() {
        dismissWatchers.removeAll()
    }

    static func dismissFromOutsideInteraction() {
        guard activePanel != nil else { return }
        if activeController?.refreshDirtyState() == true {
            releaseSuspensionIfHeld()
            return
        }
        let finish = activeFinish
        activePanel = nil
        activeController = nil
        activeFinish = nil
        finish?(nil)
    }

    private static func handleResignKey(for panel: NSPanel) {
        guard activePanel === panel else { return }
        if activeController?.refreshDirtyState() == true {
            releaseSuspensionIfHeld()
        }
    }

    private static func handleBecomeKey(for panel: NSPanel) {
        guard activePanel === panel else { return }
        acquireSuspensionIfNeeded()
    }

    private static func releaseSuspensionIfHeld() {
        activeSuspension?.release()
        activeSuspension = nil
    }

    private static func acquireSuspensionIfNeeded() {
        guard activeSuspension == nil else { return }
        activeSuspension = EventTapEngine.shared.suspendMatching(reason: "FillInPanel")
    }
}

// MARK: - Form controller

private final class FillInFormController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let formTitle: String
    private let fields: [FillField]
    private let loc: LocalizationManager
    private let onSubmit: ([Int: String]) -> Void
    private let onCancel: () -> Void
    private var values: [Int: String] = [:]
    private var initialValues: [Int: String] = [:]
    private var textFields: [Int: NSTextField] = [:]
    private var textViews: [Int: NSTextView] = [:]
    private var popups: [Int: NSPopUpButton] = [:]
    private var toggles: [Int: NSSwitch] = [:]
    private var orderedControls: [NSView] = []
    private var unsavedBadge: PillBadgeView?

    var firstControl: NSView? { orderedControls.first }
    var isDirty: Bool { collectValues() != initialValues }

    var preferredSize: NSSize {
        let fieldHeight = fields.reduce(0) { total, field in
            total + (field.kind == .area ? 112 : 54)
        }
        let spacing = max(0, fields.count - 1) * 12
        return NSSize(width: 460, height: min(540, max(240, 150 + fieldHeight + spacing)))
    }

    init(
        title: String,
        fields: [FillField],
        loc: LocalizationManager,
        onSubmit: @escaping ([Int: String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.formTitle = title
        self.fields = fields
        self.loc = loc
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(x: 0, y: 0, width: 460, height: preferredSize.height)
        let root = glass.contentView

        // Header
        let badge = IconBadgeView(symbol: "text.insert", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(formTitle, font: DevTypeTheme.font(14, .bold), color: DevTypeTheme.textPrimary)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        // The title is snippet-authored; it truncates in the header rather than widening the panel.
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.subtitle"),
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textTertiary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        let unsaved = PillBadgeView(
            text: loc.s("fillin.unsaved"),
            tint: DevTypeTheme.statusOrange,
            showsDot: true
        )
        unsaved.identifier = NSUserInterfaceItemIdentification("fillin.unsavedBadge")
        unsaved.isHidden = true
        self.unsavedBadge = unsaved

        let headerRow = NSStackView(views: [headerText, unsaved])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 10
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(headerRow)

        // Field stack. Valid snippets can contain many fill-ins and multiline rows are taller
        // than single-line rows, so the form body scrolls independently while its title and
        // Insert/Cancel actions remain reachable.
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        for field in fields {
            values[field.id] = field.defaultValue
            stack.addArrangedSubview(makeFieldView(field))
        }
        initialValues = collectValues()
        // §4: name the form container; each control inside is labelled below.
        stack.setAccessibilityRole(NSAccessibility.Role.group)
        stack.setAccessibilityLabel(loc.s("ax.fillin.form"))

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(stack)

        let formScroll = NSScrollView()
        formScroll.translatesAutoresizingMaskIntoConstraints = false
        formScroll.hasVerticalScroller = true
        formScroll.autohidesScrollers = true
        formScroll.hasHorizontalScroller = false
        formScroll.borderType = .noBorder
        formScroll.drawsBackground = false
        formScroll.documentView = document
        root.addSubview(formScroll)

        // Buttons & shortcut hints
        let hairline = DevTypeTheme.makeHairline()
        root.addSubview(hairline)

        let cancel = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancel.keyEquivalent = "\u{1b}"
        let insert = CapsuleButton(
            title: loc.s("fillin.insert"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(submitTapped)
        )
        insert.keyEquivalent = "\r"
        root.addSubview(cancel)
        root.addSubview(insert)

        let hintStack = makeFooterHintStack(hasAreaField: fields.contains { $0.kind == .area })
        root.addSubview(hintStack)

        let keyLoop: [NSView] = orderedControls + [cancel, insert]
        for idx in keyLoop.indices where idx + 1 < keyLoop.count {
            keyLoop[idx].nextKeyView = keyLoop[idx + 1]
        }
        if let first = keyLoop.first, let last = keyLoop.last, keyLoop.count > 1 {
            last.nextKeyView = first
        }

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerRow.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerRow.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            formScroll.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 16),
            formScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            formScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            formScroll.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),

            document.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancel.topAnchor, constant: -12),

            hintStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            hintStack.centerYAnchor.constraint(equalTo: cancel.centerYAnchor),
            hintStack.trailingAnchor.constraint(lessThanOrEqualTo: cancel.leadingAnchor, constant: -10),

            cancel.trailingAnchor.constraint(equalTo: insert.leadingAnchor, constant: -10),
            cancel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            insert.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            insert.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])
        view = glass
    }

    func focusFirstField() {
        for field in fields {
            let target: NSResponder?
            switch field.kind {
            case .text:
                target = textFields[field.id]
            case .area:
                target = textViews[field.id]
            case .popup:
                target = popups[field.id]
            case .part:
                target = toggles[field.id]
            }
            if let target {
                view.window?.makeFirstResponder(target)
                return
            }
        }
    }

    @discardableResult
    func refreshDirtyState() -> Bool {
        let dirty = isDirty
        unsavedBadge?.isHidden = !dirty
        return dirty
    }

    func submitFromKeyboard() { submitTapped() }

    func controlTextDidChange(_ obj: Notification) { refreshDirtyState() }
    func textDidChange(_ notification: Notification) { refreshDirtyState() }
    @objc private func controlValueChanged() { refreshDirtyState() }

    @objc private func submitTapped() { onSubmit(collectValues()) }
    @objc private func cancelTapped() { onCancel() }

    private func makeFooterHintStack(hasAreaField: Bool) -> NSStackView {
        func makeHintLabel(_ text: String) -> NSTextField {
            let label = DevTypeTheme.makeLabel(
                text,
                font: DevTypeTheme.font(9.5, .medium),
                color: DevTypeTheme.textTertiary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            return label
        }

        let insertCap = KeyCapView("⌘↩")
        let insertLabel = makeHintLabel(loc.s("fillin.insert"))
        let escCap = KeyCapView("esc")
        let escLabel = makeHintLabel(loc.s("common.cancel"))

        var views: [NSView] = [insertCap, insertLabel, escCap, escLabel]
        if hasAreaField {
            let newlineCap = KeyCapView("↩")
            let newlineLabel = makeHintLabel(loc.s("fillin.hint.newline"))
            views.append(contentsOf: [newlineCap, newlineLabel])
        }

        let stack = NSStackView(views: views)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.setCustomSpacing(10, after: insertLabel)
        if hasAreaField {
            stack.setCustomSpacing(10, after: escLabel)
        }
        stack.translatesAutoresizingMaskIntoConstraints = false
        return stack
    }

    private func collectValues() -> [Int: String] {
        var out = values
        for (id, field) in textFields { out[id] = field.stringValue }
        for (id, view) in textViews { out[id] = view.string }
        for (id, popup) in popups { out[id] = popup.titleOfSelectedItem ?? "" }
        for (id, toggle) in toggles { out[id] = toggle.state == .on ? "yes" : "no" }
        return out
    }

    private func makeFieldView(_ field: FillField) -> NSView {
        let container = NSStackView()
        container.orientation = .vertical
        container.spacing = 5
        container.alignment = .leading

        let caption = DevTypeTheme.makeLabel(
            field.name,
            font: DevTypeTheme.font(11, .semibold),
            color: DevTypeTheme.textSecondary
        )
        // §4: the caption is a sibling view of the control, so it is decoration
        // for AX purposes — every control below carries `field.name` itself.
        caption.setAccessibilityElement(false)
        // Snippet-authored, so unbounded: it truncates inside the form instead of pushing the
        // scrolled document — and with it the panel — wider.
        caption.lineBreakMode = .byTruncatingTail
        caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        container.addArrangedSubview(caption)

        switch field.kind {
        case .text:
            let input = GlassTextField()
            input.stringValue = field.defaultValue
            input.delegate = self
            input.widthAnchor.constraint(equalToConstant: 400).isActive = true
            input.setAccessibilityLabel(field.name)
            textFields[field.id] = input
            orderedControls.append(input)
            container.addArrangedSubview(input)
        case .area:
            let editorContainer = NSView()
            editorContainer.wantsLayer = true
            editorContainer.translatesAutoresizingMaskIntoConstraints = false
            editorContainer.layer?.cornerRadius = 10
            editorContainer.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
            editorContainer.layer?.borderWidth = 1
            editorContainer.layer?.borderColor = DevTypeTheme.hairline.cgColor

            let scroll = NSScrollView()
            scroll.translatesAutoresizingMaskIntoConstraints = false
            scroll.hasVerticalScroller = true
            scroll.borderType = .noBorder
            scroll.drawsBackground = false

            let text = NSTextView()
            text.string = field.defaultValue
            text.isRichText = false
            text.delegate = self
            text.font = DevTypeTheme.font(12.5)
            text.textColor = DevTypeTheme.textPrimary
            text.backgroundColor = .clear
            text.insertionPointColor = DevTypeTheme.accentBright
            text.textContainerInset = NSSize(width: 6, height: 5)
            // A document view has to be told to follow its viewport; a scroll view will not
            // size it. Without this the field keeps whatever width AppKit gave it when the
            // scroll view was first tiled — which in the AI preview panel, built the same
            // way, was zero on the shipped build, leaving the text with nowhere to draw.
            text.minSize = NSSize(width: 0, height: 0)
            text.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            text.isVerticallyResizable = true
            text.isHorizontallyResizable = false
            text.autoresizingMask = [.width]
            text.textContainer?.containerSize = NSSize(
                width: 394,
                height: CGFloat.greatestFiniteMagnitude
            )
            text.textContainer?.widthTracksTextView = true
            // §4: an unlabelled NSTextView announces only "text entry area".
            text.setAccessibilityLabel(field.name)
            scroll.documentView = text
            textViews[field.id] = text
            orderedControls.append(text)

            editorContainer.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: editorContainer.topAnchor, constant: 3),
                scroll.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor, constant: 3),
                scroll.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor, constant: -3),
                scroll.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: -3),
                editorContainer.widthAnchor.constraint(equalToConstant: 400),
                // The 3 pt chrome inset on each edge leaves an 82 pt text viewport. Keep the
                // editable region comfortably above the 80 pt usability floor rather than
                // measuring only the decorative container.
                editorContainer.heightAnchor.constraint(equalToConstant: 88)
            ])
            container.addArrangedSubview(editorContainer)
        case .popup(let options):
            let popup = NSPopUpButton()
            popup.translatesAutoresizingMaskIntoConstraints = false
            popup.addItems(withTitles: options)
            if !field.defaultValue.isEmpty, let idx = options.firstIndex(of: field.defaultValue) {
                popup.selectItem(at: idx)
            }
            popup.target = self
            popup.action = #selector(controlValueChanged)
            popup.setAccessibilityLabel(field.name)
            popups[field.id] = popup
            orderedControls.append(popup)
            container.addArrangedSubview(popup)
        case .part:
            let row = NSStackView()
            row.orientation = .horizontal
            row.alignment = .centerY
            row.spacing = 8
            let toggle = NSSwitch()
            toggle.translatesAutoresizingMaskIntoConstraints = false
            toggle.controlSize = .small
            toggle.state = (field.defaultValue.lowercased() != "no") ? .on : .off
            toggle.target = self
            toggle.action = #selector(controlValueChanged)
            let label = DevTypeTheme.makeLabel(
                loc.s("fillin.include", field.name),
                font: DevTypeTheme.font(12, .medium),
                color: DevTypeTheme.textPrimary
            )
            // §4: NSSwitch carries no title of its own; the label beside it is a
            // separate view that AppKit will not associate automatically.
            toggle.setAccessibilityLabel(loc.s("fillin.include", field.name))
            label.setAccessibilityElement(false)
            row.addArrangedSubview(toggle)
            row.addArrangedSubview(label)
            toggles[field.id] = toggle
            orderedControls.append(toggle)
            container.addArrangedSubview(row)
        }
        return container
    }
}
