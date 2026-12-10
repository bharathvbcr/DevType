import AppKit
import ExpanderEngine

private final class PanelCloseWatcher: NSObject, NSWindowDelegate {
    private let onClose: () -> Void
    init(onClose: @escaping () -> Void) { self.onClose = onClose }
    func windowWillClose(_ notification: Notification) { onClose() }
}

/// Keyable panel for the inline fill-in canvas that routes Return, Command-Return,
/// and Escape safely while respecting active IME composition (`hasMarkedText()`).
private final class FillInKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    var submitHandler: (() -> Void)?
    var cancelHandler: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return super.performKeyEquivalent(with: event) }

        let activeTextView = firstResponder as? NSTextView
        let hasIME = activeTextView?.hasMarkedText() == true

        // Escape cancels unless IME composition is active.
        if event.keyCode == 53 {
            if hasIME { return false }
            cancelHandler?()
            return true
        }

        // Return / Numpad Enter
        if event.keyCode == 36 || event.keyCode == 76 {
            let significant = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if significant == .command {
                if hasIME { return false }
                submitHandler?()
                return true
            }
            if significant.isEmpty {
                if hasIME { return false }
                if let textView = activeTextView, !textView.isFieldEditor, textView.isEditable {
                    textView.insertNewline(nil)
                    return true
                }
                submitHandler?()
                return true
            }
        }

        return super.performKeyEquivalent(with: event)
    }
}

/// Multiline fill-in text view that moves focus on Tab / Shift-Tab instead of trapping
/// keyboard traversal inside the editor, while preserving IME composition.
private final class FillInAreaTextView: NSTextView {
    override func doCommand(by selector: Selector) {
        if !hasMarkedText() {
            if selector == #selector(NSResponder.insertTab(_:)) {
                window?.selectNextKeyView(self)
                return
            }
            if selector == #selector(NSResponder.insertBacktab(_:)) {
                window?.selectPreviousKeyView(self)
                return
            }
        }
        super.doCommand(by: selector)
    }
}

/// Flow-layout row that arranges inline prose fragments and live controls (text fields,
/// popup chips) left-to-right with automatic line wrapping and accurate intrinsic height.
private final class InlineFlowRowView: NSView {
    override var isFlipped: Bool { true }

    private let items: [NSView]
    private let availableWidth: CGFloat
    private let itemSpacing: CGFloat = 4
    private let lineSpacing: CGFloat = 6

    init(items: [NSView], availableWidth: CGFloat) {
        self.items = items
        self.availableWidth = max(120, availableWidth)
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        for item in items {
            item.translatesAutoresizingMaskIntoConstraints = true
            addSubview(item)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize {
        let width = bounds.width > 1 ? bounds.width : availableWidth
        let height = computeLayout(forWidth: width, applyFrames: false)
        return NSSize(width: NSView.noIntrinsicMetric, height: height)
    }

    override func layout() {
        super.layout()
        let width = bounds.width > 1 ? bounds.width : availableWidth
        _ = computeLayout(forWidth: width, applyFrames: true)
    }

    @discardableResult
    private func computeLayout(forWidth maxWidth: CGFloat, applyFrames: Bool) -> CGFloat {
        guard !items.isEmpty else { return 0 }

        struct PlacedItem {
            let view: NSView
            let size: NSSize
            let x: CGFloat
        }

        var lines: [[PlacedItem]] = []
        var lineHeights: [CGFloat] = []
        var currentLine: [PlacedItem] = []
        var currentX: CGFloat = 0
        var currentLineHeight: CGFloat = 0

        for view in items {
            let fitting = measuredSize(for: view, maxWidth: maxWidth)
            let itemWidth = min(fitting.width, maxWidth)
            let itemSize = NSSize(width: itemWidth, height: fitting.height)

            if !currentLine.isEmpty && currentX + itemSize.width > maxWidth {
                lines.append(currentLine)
                lineHeights.append(currentLineHeight)
                currentLine = []
                currentX = 0
                currentLineHeight = 0
            }

            currentLine.append(PlacedItem(view: view, size: itemSize, x: currentX))
            currentX += itemSize.width + itemSpacing
            currentLineHeight = max(currentLineHeight, itemSize.height)
        }

        if !currentLine.isEmpty {
            lines.append(currentLine)
            lineHeights.append(currentLineHeight)
        }

        var y: CGFloat = 0
        for (lineIndex, line) in lines.enumerated() {
            let rowHeight = lineHeights[lineIndex]
            if applyFrames {
                for placed in line {
                    let itemY = y + floor((rowHeight - placed.size.height) / 2)
                    placed.view.frame = NSRect(
                        x: placed.x,
                        y: itemY,
                        width: placed.size.width,
                        height: placed.size.height
                    )
                }
            }
            y += rowHeight
            if lineIndex + 1 < lines.count {
                y += lineSpacing
            }
        }
        return max(y, 20)
    }

    private func measuredSize(for view: NSView, maxWidth: CGFloat) -> NSSize {
        if let field = view as? NSTextField, field.isEditable {
            let sample = (field.stringValue.isEmpty ? (field.placeholderString ?? " ") : field.stringValue) as NSString
            let textWidth = ceil(sample.size(withAttributes: [.font: field.font ?? DevTypeTheme.font(12.5)]).width) + 22
            let width = min(max(textWidth, 110), min(maxWidth, 220))
            return NSSize(width: width, height: 24)
        }
        if let popup = view as? NSPopUpButton {
            let intrinsic = popup.intrinsicContentSize
            let width = min(max(intrinsic.width, 76), min(maxWidth, 200))
            return NSSize(width: width, height: max(intrinsic.height, 24))
        }
        let intrinsic = view.intrinsicContentSize
        let width = intrinsic.width == NSView.noIntrinsicMetric ? maxWidth : min(ceil(intrinsic.width), maxWidth)
        let height = intrinsic.height == NSView.noIntrinsicMetric ? 20 : ceil(intrinsic.height)
        return NSSize(width: max(width, 2), height: max(height, 18))
    }
}

/// Floating glass panel that collects fill-in values inline inside the rendered snippet document.
enum FillInPanel {
    static let panelWidth: CGFloat = 460
    static let maxPanelHeight: CGFloat = 540

    private static var closeWatcher: PanelCloseWatcher?
    /// Single-instance state. Two stacked forms would each hold a matching
    /// suspension and silently disable expansion app-wide until both were dealt
    /// with — and pixel-identical centered forms make the stack invisible.
    private static var activePanel: NSPanel?
    private static var activeFinish: (([Int: String]?) -> Void)?
    private static let dismissWatchers = PanelDismissWatchers()

    /// Backward-compatible entry point for callers with flat `FillField` metadata.
    @discardableResult
    static func present(
        title: String,
        fields: [FillField],
        loc: LocalizationManager = .shared,
        completion: @escaping ([Int: String]?) -> Void
    ) -> NSPanel {
        present(
            title: title,
            document: FillInDocument.fallback(fields: fields),
            loc: loc,
            completion: completion
        )
    }

    @discardableResult
    static func present(
        title: String,
        document: FillInDocument,
        loc: LocalizationManager = .shared,
        completion: @escaping ([Int: String]?) -> Void
    ) -> NSPanel {
        // A second fill-in request cancels the pending form instead of stacking:
        // finishing with nil releases its suspension and re-injects the old trigger.
        activeFinish?(nil)

        let suspension = EventTapEngine.shared.suspendMatching(reason: "FillInPanel")

        let panel = FillInKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 260),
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
            document: document,
            loc: loc,
            onSubmit: { finish($0) },
            onCancel: { finish(nil) }
        )
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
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

// MARK: - Inline document canvas controller

private final class FillInFormController: NSViewController {
    private let formTitle: String
    private let document: FillInDocument
    private let loc: LocalizationManager
    private let onSubmit: ([Int: String]) -> Void
    private let onCancel: () -> Void

    private var values: [Int: String] = [:]
    private var textFields: [Int: NSTextField] = [:]
    private var textViews: [Int: NSTextView] = [:]
    private var popups: [Int: NSPopUpButton] = [:]
    private var toggles: [Int: NSSwitch] = [:]
    private var sectionBodies: [Int: (container: NSView, controls: [NSView])] = [:]
    private var orderedControls: [NSView] = []

    /// Inner width available inside the dark recessed document card (460 - 40 outer - 28 card inset).
    private static let canvasInnerWidth: CGFloat = 388

    var preferredSize: NSSize {
        let estimated = estimateSegmentsHeight(document.segments)
        let chromeHeight: CGFloat = 166
        let height = min(FillInPanel.maxPanelHeight, max(260, chromeHeight + estimated))
        return NSSize(width: FillInPanel.panelWidth, height: height)
    }

    init(
        title: String,
        document: FillInDocument,
        loc: LocalizationManager,
        onSubmit: @escaping ([Int: String]) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.formTitle = title
        self.document = document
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
        glass.frame = NSRect(x: 0, y: 0, width: FillInPanel.panelWidth, height: preferredSize.height)
        let root = glass.contentView

        // Header
        let badge = IconBadgeView(symbol: "text.insert", tint: DevTypeTheme.accent, size: 34, pointSize: 15)
        let titleLabel = DevTypeTheme.makeLabel(formTitle, font: DevTypeTheme.font(14.5, .bold), color: DevTypeTheme.textPrimary)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        // The title is snippet-authored; it truncates in the header rather than widening the panel.
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.subtitle"),
            font: DevTypeTheme.font(11),
            color: DevTypeTheme.textTertiary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.lineBreakMode = .byTruncatingTail
        subtitleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let headerText = NSStackView(views: [titleLabel, subtitleLabel])
        headerText.orientation = .vertical
        headerText.alignment = .leading
        headerText.spacing = 2
        headerText.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(headerText)

        // Unified dark recessed document canvas card
        let canvasCard = NSView()
        canvasCard.wantsLayer = true
        canvasCard.translatesAutoresizingMaskIntoConstraints = false
        canvasCard.layer?.cornerRadius = 12
        canvasCard.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        canvasCard.layer?.borderWidth = 1
        canvasCard.layer?.borderColor = DevTypeTheme.hairline.cgColor
        root.addSubview(canvasCard)

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        for field in document.fields {
            values[field.id] = field.defaultValue
        }

        let built = buildSegmentViews(document.segments, availableWidth: Self.canvasInnerWidth)
        for view in built.views {
            stack.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        // §4: name the form container; each control inside is labelled below.
        stack.setAccessibilityRole(NSAccessibility.Role.group)
        stack.setAccessibilityLabel(loc.s("ax.fillin.form"))

        let documentView = FlippedView()
        documentView.translatesAutoresizingMaskIntoConstraints = false
        documentView.addSubview(stack)

        let formScroll = NSScrollView()
        formScroll.translatesAutoresizingMaskIntoConstraints = false
        formScroll.hasVerticalScroller = true
        formScroll.autohidesScrollers = true
        formScroll.hasHorizontalScroller = false
        formScroll.borderType = .noBorder
        formScroll.drawsBackground = false
        formScroll.documentView = documentView
        canvasCard.addSubview(formScroll)

        // Footer buttons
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

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerText.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 12),
            headerText.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerText.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            canvasCard.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            canvasCard.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            canvasCard.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            canvasCard.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -14),

            formScroll.topAnchor.constraint(equalTo: canvasCard.topAnchor, constant: 12),
            formScroll.leadingAnchor.constraint(equalTo: canvasCard.leadingAnchor, constant: 12),
            formScroll.trailingAnchor.constraint(equalTo: canvasCard.trailingAnchor, constant: -12),
            formScroll.bottomAnchor.constraint(equalTo: canvasCard.bottomAnchor, constant: -12),

            documentView.widthAnchor.constraint(equalTo: formScroll.contentView.widthAnchor),
            stack.topAnchor.constraint(equalTo: documentView.topAnchor),
            stack.leadingAnchor.constraint(equalTo: documentView.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: documentView.trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: documentView.bottomAnchor),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancel.topAnchor, constant: -12),

            cancel.trailingAnchor.constraint(equalTo: insert.leadingAnchor, constant: -10),
            cancel.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            insert.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            insert.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        wireKeyViewLoop()
        view = glass
    }

    func focusFirstField() {
        for control in orderedControls {
            if let field = control as? NSTextField, field.isEditable, field.isEnabled {
                view.window?.makeFirstResponder(field)
                return
            }
            if let textView = control as? NSTextView, textView.isEditable {
                view.window?.makeFirstResponder(textView)
                return
            }
        }
        if let first = orderedControls.first {
            view.window?.makeFirstResponder(first)
        }
    }

    func submitFromKeyboard() { submitTapped() }
    func cancelFromKeyboard() { cancelTapped() }

    @objc private func submitTapped() { onSubmit(collectValues()) }
    @objc private func cancelTapped() { onCancel() }

    private func collectValues() -> [Int: String] {
        var out = values
        for (id, field) in textFields { out[id] = field.stringValue }
        for (id, view) in textViews { out[id] = view.string }
        for (id, popup) in popups { out[id] = popup.titleOfSelectedItem ?? "" }
        for (id, toggle) in toggles { out[id] = toggle.state == .on ? "yes" : "no" }
        return out
    }

    private func wireKeyViewLoop() {
        guard orderedControls.count > 1 else { return }
        for index in orderedControls.indices {
            let nextIndex = (index + 1) % orderedControls.count
            orderedControls[index].nextKeyView = orderedControls[nextIndex]
        }
    }

    // MARK: - Segment rendering

    private func buildSegmentViews(
        _ segments: [FillInSegment],
        availableWidth: CGFloat
    ) -> (views: [NSView], controls: [NSView]) {
        var blockViews: [NSView] = []
        var sectionControls: [NSView] = []
        var inlineItems: [NSView] = []

        func flushInlineLine() {
            guard !inlineItems.isEmpty else { return }
            let row = InlineFlowRowView(items: inlineItems, availableWidth: availableWidth)
            blockViews.append(row)
            inlineItems = []
        }

        for segment in segments {
            switch segment {
            case .text(let text):
                let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
                for (lineIndex, rawLine) in lines.enumerated() {
                    if lineIndex > 0 {
                        flushInlineLine()
                    }
                    let lineText = String(rawLine)
                    if !lineText.isEmpty {
                        appendProseFragments(lineText, into: &inlineItems)
                    }
                }

            case .field(let field):
                values[field.id] = field.defaultValue
                switch field.kind {
                case .text:
                    let input = makeInlineTextField(field)
                    inlineItems.append(input)
                    orderedControls.append(input)
                    sectionControls.append(input)

                case .popup(let options):
                    let popup = makeInlinePopup(field, options: options)
                    inlineItems.append(popup)
                    orderedControls.append(popup)
                    sectionControls.append(popup)

                case .area:
                    flushInlineLine()
                    let (areaContainer, textView) = makeMultilineAreaView(field, width: availableWidth)
                    blockViews.append(areaContainer)
                    orderedControls.append(textView)
                    sectionControls.append(textView)

                case .part:
                    flushInlineLine()
                    let card = makeOptionalSectionCard(field: field, children: [], availableWidth: availableWidth)
                    blockViews.append(card.view)
                    sectionControls.append(contentsOf: card.controls)
                }

            case .optionalSection(let field, let children):
                flushInlineLine()
                values[field.id] = field.defaultValue
                let card = makeOptionalSectionCard(field: field, children: children, availableWidth: availableWidth)
                blockViews.append(card.view)
                sectionControls.append(contentsOf: card.controls)
            }
        }

        flushInlineLine()
        return (blockViews, sectionControls)
    }

    private func appendProseFragments(_ text: String, into items: inout [NSView]) {
        // Split into word-sized tokens so surrounding prose wraps naturally alongside inline controls.
        var current = ""
        for ch in text {
            current.append(ch)
            if ch == " " || ch == "\t" {
                items.append(makeProseLabel(current))
                current = ""
            }
        }
        if !current.isEmpty {
            items.append(makeProseLabel(current))
        }
    }

    private func makeProseLabel(_ text: String) -> NSTextField {
        let label = DevTypeTheme.makeLabel(
            text,
            font: DevTypeTheme.font(13),
            color: DevTypeTheme.textPrimary
        )
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return label
    }

    private func makeInlineTextField(_ field: FillField) -> NSTextField {
        let input = GlassTextField()
        input.font = DevTypeTheme.font(12.5)
        input.stringValue = field.defaultValue
        if !field.name.isEmpty {
            input.placeholderString = field.name
        }
        input.setAccessibilityLabel(field.name)
        textFields[field.id] = input
        return input
    }

    private func makeInlinePopup(_ field: FillField, options: [String]) -> NSPopUpButton {
        let popup = NSPopUpButton()
        popup.controlSize = .small
        popup.font = DevTypeTheme.font(12, .medium)
        popup.addItems(withTitles: options)
        if !field.defaultValue.isEmpty, let idx = options.firstIndex(of: field.defaultValue) {
            popup.selectItem(at: idx)
        }
        popup.setAccessibilityLabel(field.name)
        popups[field.id] = popup
        return popup
    }

    private func makeMultilineAreaView(_ field: FillField, width: CGFloat) -> (NSView, NSTextView) {
        let wrapper = NSStackView()
        wrapper.orientation = .vertical
        wrapper.alignment = .leading
        wrapper.spacing = 4
        wrapper.translatesAutoresizingMaskIntoConstraints = false

        if !field.name.isEmpty {
            let caption = DevTypeTheme.makeLabel(
                field.name,
                font: DevTypeTheme.font(10.5, .semibold),
                color: DevTypeTheme.textTertiary
            )
            caption.setAccessibilityElement(false)
            caption.lineBreakMode = .byTruncatingTail
            caption.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            wrapper.addArrangedSubview(caption)
        }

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
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let text = FillInAreaTextView()
        text.string = field.defaultValue
        text.isRichText = false
        text.font = DevTypeTheme.font(12.5)
        text.textColor = DevTypeTheme.textPrimary
        text.backgroundColor = .clear
        text.insertionPointColor = DevTypeTheme.accentBright
        text.textContainerInset = NSSize(width: 6, height: 5)
        text.minSize = NSSize(width: 0, height: 0)
        text.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.containerSize = NSSize(
            width: max(120, width - 12),
            height: CGFloat.greatestFiniteMagnitude
        )
        text.textContainer?.widthTracksTextView = true
        // §4: an unlabelled NSTextView announces only "text entry area".
        text.setAccessibilityLabel(field.name)
        scroll.documentView = text
        textViews[field.id] = text

        editorContainer.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: editorContainer.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: editorContainer.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: editorContainer.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: editorContainer.bottomAnchor, constant: -3),
            // Keep the editable scroll viewport comfortably above the 80 pt usability floor.
            editorContainer.heightAnchor.constraint(equalToConstant: 88)
        ])

        wrapper.addArrangedSubview(editorContainer)
        editorContainer.widthAnchor.constraint(equalTo: wrapper.widthAnchor).isActive = true
        return (wrapper, text)
    }

    private func makeOptionalSectionCard(
        field: FillField,
        children: [FillInSegment],
        availableWidth: CGFloat
    ) -> (view: NSView, controls: [NSView]) {
        let card = NSView()
        card.wantsLayer = true
        card.translatesAutoresizingMaskIntoConstraints = false
        card.layer?.cornerRadius = 8
        card.layer?.backgroundColor = DevTypeTheme.cardBackground.cgColor
        card.layer?.borderWidth = 1
        card.layer?.borderColor = DevTypeTheme.hairline.cgColor

        let cardStack = NSStackView()
        cardStack.orientation = .vertical
        cardStack.alignment = .leading
        cardStack.spacing = 8
        cardStack.translatesAutoresizingMaskIntoConstraints = false

        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let toggle = NSSwitch()
        toggle.translatesAutoresizingMaskIntoConstraints = false
        toggle.controlSize = .small
        let isInitiallyOn = field.defaultValue.lowercased() != "no"
        toggle.state = isInitiallyOn ? .on : .off
        toggle.tag = field.id
        toggle.target = self
        toggle.action = #selector(optionalSectionToggled(_:))
        let includeTitle = loc.s("fillin.include", field.name)
        toggle.setAccessibilityLabel(includeTitle)
        toggles[field.id] = toggle
        orderedControls.append(toggle)

        let label = DevTypeTheme.makeLabel(
            includeTitle,
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textSecondary
        )
        label.lineBreakMode = .byTruncatingTail
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setAccessibilityElement(false)

        headerRow.addArrangedSubview(toggle)
        headerRow.addArrangedSubview(label)
        cardStack.addArrangedSubview(headerRow)
        headerRow.widthAnchor.constraint(lessThanOrEqualTo: cardStack.widthAnchor).isActive = true

        var allControls: [NSView] = [toggle]

        if !children.isEmpty {
            let bodyStack = NSStackView()
            bodyStack.orientation = .vertical
            bodyStack.alignment = .leading
            bodyStack.spacing = 8
            bodyStack.translatesAutoresizingMaskIntoConstraints = false

            let builtChildren = buildSegmentViews(children, availableWidth: max(120, availableWidth - 24))
            for childView in builtChildren.views {
                bodyStack.addArrangedSubview(childView)
                childView.widthAnchor.constraint(equalTo: bodyStack.widthAnchor).isActive = true
            }
            allControls.append(contentsOf: builtChildren.controls)
            cardStack.addArrangedSubview(bodyStack)
            bodyStack.widthAnchor.constraint(equalTo: cardStack.widthAnchor).isActive = true

            sectionBodies[field.id] = (container: bodyStack, controls: builtChildren.controls)
            applyOptionalSectionState(fieldID: field.id, isOn: isInitiallyOn)
        }

        card.addSubview(cardStack)
        NSLayoutConstraint.activate([
            cardStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            cardStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            cardStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
            cardStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10)
        ])

        return (card, allControls)
    }

    @objc private func optionalSectionToggled(_ sender: NSSwitch) {
        let isOn = sender.state == .on
        values[sender.tag] = isOn ? "yes" : "no"
        applyOptionalSectionState(fieldID: sender.tag, isOn: isOn)
    }

    private func applyOptionalSectionState(fieldID: Int, isOn: Bool) {
        guard let section = sectionBodies[fieldID] else { return }
        section.container.alphaValue = isOn ? 1.0 : 0.35
        for control in section.controls {
            if let nsControl = control as? NSControl {
                nsControl.isEnabled = isOn
            } else if let textView = control as? NSTextView {
                textView.isEditable = isOn
                textView.isSelectable = isOn
            }
        }
    }

    private func estimateSegmentsHeight(_ segments: [FillInSegment]) -> CGFloat {
        var total: CGFloat = 24
        for segment in segments {
            switch segment {
            case .text(let text):
                let newlineCount = text.filter { $0 == "\n" }.count
                let wrappedLines = max(1, Int(ceil(Double(text.count) / 48.0)))
                total += CGFloat(max(newlineCount + 1, wrappedLines)) * 22
            case .field(let field):
                switch field.kind {
                case .area: total += 116
                case .text, .popup: total += 34
                case .part: total += 46
                }
            case .optionalSection(_, let children):
                total += 52 + (children.isEmpty ? 0 : estimateSegmentsHeight(children))
            }
        }
        return total
    }
}
