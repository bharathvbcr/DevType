import AppKit
import ExpanderEngine

private final class PanelCloseWatcher: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowWillClose(_ notification: Notification) { onClose() }
}

private final class FillInTextView: NSTextView {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let result = super.becomeFirstResponder()
        if result { onFocus?() }
        return result
    }
}

/// Floating glass panel that collects fill-in values before an expansion completes.
enum FillInPanel {
    static let singlePaneWidth: CGFloat = 460
    static let splitPaneWidth: CGFloat = 740

    private static var closeWatcher: PanelCloseWatcher?
    /// Single-instance state. Two stacked forms would each hold a matching
    /// suspension and silently disable expansion app-wide until both were dealt
    /// with — and pixel-identical centered forms make the stack invisible.
    private static var activePanel: NSPanel?
    private static var activeFinish: (([Int: String]?) -> Void)?
    private static let dismissWatchers = PanelDismissWatchers()

    @discardableResult
    static func present(
        title: String,
        fields: [FillField],
        loc: LocalizationManager = .shared,
        preview: (([Int: String]) -> FillInPreview)? = nil,
        completion: @escaping ([Int: String]?) -> Void
    ) -> NSPanel {
        // A second fill-in request cancels the pending form instead of stacking:
        // finishing with nil releases its suspension and re-injects the old trigger.
        activeFinish?(nil)

        let suspension = EventTapEngine.shared.suspendMatching(reason: "FillInPanel")

        let initialWidth = preview == nil ? singlePaneWidth : splitPaneWidth
        let panel = KeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: initialWidth, height: 240),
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
            suspension.release()
            removeDismissWatchers()
            panel.close()
            completion(values)
        }

        let watcher = PanelCloseWatcher { finish(nil) }
        closeWatcher = watcher
        panel.delegate = watcher

        let controller = FillInFormController(
            title: title.isEmpty ? loc.s("fillin.title") : title,
            fields: fields,
            loc: loc,
            preview: preview,
            onSubmit: { finish($0) },
            onCancel: { finish(nil) }
        )
        panel.contentView = controller.view
        panel.setContentSize(controller.preferredSize)
        // Fixed for the life of the form: a snippet-authored title or field name must truncate
        // inside the panel, never push the Insert / Cancel buttons off it. See `dtLockContentSize`.
        panel.dtLockContentSize(controller.preferredSize)
        panel.center()

        NSApp.activate(ignoringOtherApps: true)
        WindowOrdering.makeKeyAndOrderFront(panel, context: "FillIn")
        controller.focusFirstField()

        activePanel = panel
        activeFinish = finish
        installDismissWatchers(for: panel)
        return panel
    }

    // MARK: - Dismissal on outside interaction

    /// An abandoned form keeps matching suspended invisibly everywhere — the menu
    /// bar still shows Active and nothing on screen says why. Like the palettes,
    /// any outside interaction finishes the form as a cancellation.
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

    private static func dismissFromOutsideInteraction() {
        guard activePanel != nil else { return }
        let finish = activeFinish
        activePanel = nil
        activeFinish = nil
        finish?(nil)
    }
}

// MARK: - Form controller

private final class FillInFormController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let formTitle: String
    private let fields: [FillField]
    private let loc: LocalizationManager
    private let previewProvider: (([Int: String]) -> FillInPreview)?
    private let onSubmit: ([Int: String]) -> Void
    private let onCancel: () -> Void
    private var values: [Int: String] = [:]
    private var textFields: [Int: GlassTextField] = [:]
    private var textViews: [Int: FillInTextView] = [:]
    private var popups: [Int: NSPopUpButton] = [:]
    private var toggles: [Int: NSSwitch] = [:]
    private var focusableControls: [NSView] = []
    private var activeFieldID: Int?
    private var previewTextView: NSTextView?

    private var showsPreview: Bool { previewProvider != nil }
    private var fieldColumnWidth: CGFloat { showsPreview ? 320 : 400 }

    var preferredSize: NSSize {
        let fieldHeight = fields.reduce(0) { total, field in
            total + (field.kind == .area ? 112 : 54)
        }
        let spacing = max(0, fields.count - 1) * 12
        if showsPreview {
            return NSSize(
                width: FillInPanel.splitPaneWidth,
                height: min(540, max(360, 170 + fieldHeight + spacing))
            )
        }
        return NSSize(
            width: FillInPanel.singlePaneWidth,
            height: min(540, max(240, 150 + fieldHeight + spacing))
        )
    }

    init(
        title: String,
        fields: [FillField],
        loc: LocalizationManager,
        preview: (([Int: String]) -> FillInPreview)?,
        onSubmit: @escaping ([Int: String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.formTitle = title
        self.fields = fields
        self.loc = loc
        self.previewProvider = preview
        self.onSubmit = onSubmit
        self.onCancel = onCancel
        self.activeFieldID = fields.first?.id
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
        glass.frame = NSRect(origin: .zero, size: preferredSize)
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

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 1
        headerText.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(headerText)

        let headerHairline = DevTypeTheme.makeHairline()
        if showsPreview {
            root.addSubview(headerHairline)
        }

        // Field stack. Valid snippets can contain many fill-ins and multiline rows are taller
        // than single-line rows, so the form body scrolls independently while its title and
        // Insert/Cancel actions remain reachable.
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false

        for field in fields {
            values[field.id] = field.defaultValue
            stack.addArrangedSubview(makeFieldView(field))
        }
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

        // Optional right-hand live preview pane.
        let verticalDivider = NSView()
        verticalDivider.wantsLayer = true
        verticalDivider.translatesAutoresizingMaskIntoConstraints = false
        verticalDivider.layer?.backgroundColor = DevTypeTheme.hairline.cgColor

        let previewCaption = DevTypeTheme.makeLabel(
            loc.s("fillin.preview"),
            font: DevTypeTheme.font(11, .semibold),
            color: DevTypeTheme.textSecondary
        )
        previewCaption.translatesAutoresizingMaskIntoConstraints = false
        previewCaption.setAccessibilityElement(false)

        let previewBox = NSView()
        previewBox.wantsLayer = true
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.layer?.cornerRadius = 10
        previewBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        previewBox.layer?.borderWidth = 1
        previewBox.layer?.borderColor = DevTypeTheme.hairline.cgColor

        if showsPreview {
            let previewScroll = NSScrollView()
            previewScroll.translatesAutoresizingMaskIntoConstraints = false
            previewScroll.hasVerticalScroller = true
            previewScroll.autohidesScrollers = true
            previewScroll.hasHorizontalScroller = false
            previewScroll.borderType = .noBorder
            previewScroll.drawsBackground = false

            let previewText = NSTextView()
            previewText.isEditable = false
            previewText.isSelectable = true
            previewText.isRichText = true
            previewText.drawsBackground = false
            previewText.backgroundColor = .clear
            previewText.font = DevTypeTheme.font(12.5)
            previewText.textColor = DevTypeTheme.textPrimary
            previewText.textContainerInset = NSSize(width: 10, height: 10)
            previewText.minSize = NSSize(width: 0, height: 0)
            previewText.maxSize = NSSize(
                width: CGFloat.greatestFiniteMagnitude,
                height: CGFloat.greatestFiniteMagnitude
            )
            previewText.isVerticallyResizable = true
            previewText.isHorizontallyResizable = false
            previewText.autoresizingMask = [.width]
            previewText.textContainer?.containerSize = NSSize(
                width: 310,
                height: CGFloat.greatestFiniteMagnitude
            )
            previewText.textContainer?.widthTracksTextView = true
            previewText.setAccessibilityLabel(loc.s("ax.fillin.preview"))
            previewScroll.documentView = previewText
            previewTextView = previewText

            previewBox.addSubview(previewScroll)
            root.addSubview(verticalDivider)
            root.addSubview(previewCaption)
            root.addSubview(previewBox)

            NSLayoutConstraint.activate([
                previewScroll.topAnchor.constraint(equalTo: previewBox.topAnchor, constant: 2),
                previewScroll.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 2),
                previewScroll.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -2),
                previewScroll.bottomAnchor.constraint(equalTo: previewBox.bottomAnchor, constant: -2),
            ])
        }

        // Buttons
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

        var constraints: [NSLayoutConstraint] = [
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerText.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            document.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: document.topAnchor),
            stack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: document.bottomAnchor),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancel.topAnchor, constant: -12),

            cancel.trailingAnchor.constraint(equalTo: insert.leadingAnchor, constant: -10),
            cancel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            insert.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            insert.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ]

        if showsPreview {
            constraints.append(contentsOf: [
                headerHairline.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
                headerHairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
                headerHairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),

                formScroll.topAnchor.constraint(equalTo: headerHairline.bottomAnchor, constant: 14),
                formScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                formScroll.widthAnchor.constraint(equalToConstant: 332),
                formScroll.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),

                verticalDivider.topAnchor.constraint(equalTo: headerHairline.bottomAnchor),
                verticalDivider.bottomAnchor.constraint(equalTo: hairline.topAnchor),
                verticalDivider.leadingAnchor.constraint(equalTo: formScroll.trailingAnchor, constant: 16),
                verticalDivider.widthAnchor.constraint(equalToConstant: 1),

                previewCaption.topAnchor.constraint(equalTo: headerHairline.bottomAnchor, constant: 14),
                previewCaption.leadingAnchor.constraint(equalTo: verticalDivider.trailingAnchor, constant: 18),
                previewCaption.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

                previewBox.topAnchor.constraint(equalTo: previewCaption.bottomAnchor, constant: 8),
                previewBox.leadingAnchor.constraint(equalTo: previewCaption.leadingAnchor),
                previewBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                previewBox.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),
            ])
        } else {
            constraints.append(contentsOf: [
                formScroll.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 16),
                formScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
                formScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
                formScroll.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),
            ])
        }

        NSLayoutConstraint.activate(constraints)

        // Explicit Tab key-view loop across all form controls and footer actions.
        let loop: [NSView] = focusableControls + [cancel, insert]
        for index in loop.indices {
            loop[index].nextKeyView = loop[(index + 1) % loop.count]
        }

        view = glass
        refreshPreview()
    }

    func focusFirstField() {
        for field in fields {
            switch field.kind {
            case .text:
                if let control = textFields[field.id] {
                    activeFieldID = field.id
                    view.window?.makeFirstResponder(control)
                    refreshPreview()
                    return
                }
            case .area:
                if let control = textViews[field.id] {
                    activeFieldID = field.id
                    view.window?.makeFirstResponder(control)
                    refreshPreview()
                    return
                }
            default:
                continue
            }
        }
        if let firstControl = focusableControls.first {
            activeFieldID = fields.first?.id
            view.window?.makeFirstResponder(firstControl)
            refreshPreview()
        }
    }

    @objc private func submitTapped() { onSubmit(collectValues()) }
    @objc private func cancelTapped() { onCancel() }

    @objc private func popupChanged(_ sender: NSPopUpButton) {
        activeFieldID = sender.tag
        refreshPreview()
    }

    @objc private func toggleChanged(_ sender: NSSwitch) {
        activeFieldID = sender.tag
        refreshPreview()
    }

    // MARK: - Live change delegates

    func controlTextDidBeginEditing(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            activeFieldID = field.tag
            refreshPreview()
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            activeFieldID = field.tag
        }
        refreshPreview()
    }

    func textDidBeginEditing(_ notification: Notification) {
        if let textView = notification.object as? NSTextView,
           let id = textViews.first(where: { $0.value === textView })?.key {
            activeFieldID = id
            refreshPreview()
        }
    }

    func textDidChange(_ notification: Notification) {
        if let textView = notification.object as? NSTextView,
           let id = textViews.first(where: { $0.value === textView })?.key {
            activeFieldID = id
        }
        refreshPreview()
    }

    private func refreshPreview() {
        guard let previewProvider, let previewTextView else { return }
        let result = previewProvider(collectValues())
        let displayText = result.failure?.message ?? result.text

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4

        let baseAttributes: [NSAttributedString.Key: Any] = [
            .font: DevTypeTheme.font(12.5),
            .foregroundColor: result.failure == nil ? DevTypeTheme.textPrimary : DevTypeTheme.accentBright,
            .paragraphStyle: paragraph
        ]
        let attributed = NSMutableAttributedString(string: displayText, attributes: baseAttributes)

        if result.failure == nil, let activeID = activeFieldID, let ranges = result.fieldRanges[activeID] {
            let totalLength = attributed.length
            let highlightAttributes: [NSAttributedString.Key: Any] = [
                .backgroundColor: DevTypeTheme.accent.withAlphaComponent(0.22),
                .foregroundColor: DevTypeTheme.accentBright,
                .font: DevTypeTheme.font(12.5, .medium)
            ]
            for range in ranges {
                guard range.location >= 0, range.length > 0, range.location + range.length <= totalLength else {
                    continue
                }
                attributed.addAttributes(highlightAttributes, range: range)
            }
        }

        previewTextView.textStorage?.setAttributedString(attributed)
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

        if field.kind != .part {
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
        }

        switch field.kind {
        case .text:
            let input = GlassTextField()
            input.stringValue = field.defaultValue
            input.tag = field.id
            input.delegate = self
            input.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
            input.widthAnchor.constraint(equalToConstant: fieldColumnWidth).isActive = true
            input.setAccessibilityLabel(field.name)
            textFields[field.id] = input
            focusableControls.append(input)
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

            let text = FillInTextView()
            text.string = field.defaultValue
            text.isRichText = false
            text.font = DevTypeTheme.font(12.5)
            text.textColor = DevTypeTheme.textPrimary
            text.backgroundColor = .clear
            text.insertionPointColor = DevTypeTheme.accentBright
            text.textContainerInset = NSSize(width: 6, height: 5)
            text.delegate = self
            text.onFocus = { [weak self] in
                self?.activeFieldID = field.id
                self?.refreshPreview()
            }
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
                width: fieldColumnWidth - 6,
                height: CGFloat.greatestFiniteMagnitude
            )
            text.textContainer?.widthTracksTextView = true
            // §4: an unlabelled NSTextView announces only "text entry area".
            text.setAccessibilityLabel(field.name)
            scroll.documentView = text
            textViews[field.id] = text
            focusableControls.append(text)

            editorContainer.addSubview(scroll)
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: editorContainer.topAnchor, constant: 3),
                scroll.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor, constant: 3),
                scroll.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor, constant: -3),
                scroll.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: -3),
                editorContainer.widthAnchor.constraint(equalToConstant: fieldColumnWidth),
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
            popup.tag = field.id
            popup.target = self
            popup.action = #selector(popupChanged(_:))
            popup.lineBreakMode = .byTruncatingTail
            popup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            popup.widthAnchor.constraint(equalToConstant: fieldColumnWidth).isActive = true
            popup.setAccessibilityLabel(field.name)
            popups[field.id] = popup
            focusableControls.append(popup)
            container.addArrangedSubview(popup)
        case .part:
            let row = NSView()
            row.translatesAutoresizingMaskIntoConstraints = false

            let toggle = NSSwitch()
            toggle.translatesAutoresizingMaskIntoConstraints = false
            toggle.controlSize = .small
            toggle.state = (field.defaultValue.lowercased() != "no") ? .on : .off
            toggle.tag = field.id
            toggle.target = self
            toggle.action = #selector(toggleChanged(_:))

            let label = DevTypeTheme.makeLabel(
                loc.s("fillin.include", field.name),
                font: DevTypeTheme.font(12, .medium),
                color: DevTypeTheme.textPrimary
            )
            label.translatesAutoresizingMaskIntoConstraints = false
            label.lineBreakMode = .byTruncatingTail
            label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            // §4: NSSwitch carries no title of its own; the label beside it is a
            // separate view that AppKit will not associate automatically.
            toggle.setAccessibilityLabel(loc.s("fillin.include", field.name))
            label.setAccessibilityElement(false)

            row.addSubview(label)
            row.addSubview(toggle)
            NSLayoutConstraint.activate([
                row.widthAnchor.constraint(equalToConstant: fieldColumnWidth),
                row.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
                label.leadingAnchor.constraint(equalTo: row.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
                label.trailingAnchor.constraint(lessThanOrEqualTo: toggle.leadingAnchor, constant: -10),
                toggle.trailingAnchor.constraint(equalTo: row.trailingAnchor),
                toggle.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            ])
            toggles[field.id] = toggle
            focusableControls.append(toggle)
            container.addArrangedSubview(row)
        }
        return container
    }
}
