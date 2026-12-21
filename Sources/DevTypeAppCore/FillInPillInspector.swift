import AppKit
import ExpanderEngine

/// Popover inspector attached to a visual fill-in pill in `SnippetEditorSheet`.
/// Uses `FillInBuilder` to regenerate the underlying `%fill...%` macro and validates
/// `%fillpart` content live via `FillInBuilder.contentIsRepresentable(_:)`.
final class FillInPillInspectorController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let initialToken: FillInTokenKind
    private let loc: LocalizationManager
    private let onApply: (FillInTokenAttachment) -> Void
    private let onCancel: () -> Void

    let nameField = GlassTextField()
    let defaultField = GlassTextField()
    let multilineTextView = NSTextView()
    let includeByDefaultSwitch = NSSwitch()
    let rememberLastValueSwitch = NSSwitch()
    let validationLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(10.5, .medium),
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    private var applyButton: CapsuleButton?

    init(
        token: FillInTokenKind,
        loc: LocalizationManager = .shared,
        onApply: @escaping (FillInTokenAttachment) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialToken = token
        self.loc = loc
        self.onApply = onApply
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    var isContentValid: Bool {
        if case .fillPart = initialToken {
            return FillInBuilder.contentIsRepresentable(multilineTextView.string)
        }
        return true
    }

    override func loadView() {
        let width: CGFloat = 300
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 220))
        root.translatesAutoresizingMaskIntoConstraints = false

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false

        // Header
        let headerRow = NSStackView()
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        let badge = IconBadgeView(symbol: initialToken.symbolName, tint: DevTypeTheme.accent, size: 26, pointSize: 12)
        let titleLabel = DevTypeTheme.makeLabel(
            headerTitle(for: initialToken),
            font: DevTypeTheme.font(13, .bold),
            color: DevTypeTheme.textPrimary
        )
        headerRow.addArrangedSubview(badge)
        headerRow.addArrangedSubview(titleLabel)
        stack.addArrangedSubview(headerRow)

        // Field Name
        let nameCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.name"))
        nameField.stringValue = initialName(for: initialToken)
        nameField.delegate = self
        nameField.setAccessibilityLabel(loc.s("fillin.inspector.name"))
        stack.addArrangedSubview(nameCaption)
        stack.addArrangedSubview(nameField)
        nameField.widthAnchor.constraint(equalToConstant: width - 32).isActive = true

        // Type-specific fields
        switch initialToken {
        case .fillText(_, let defaultValue, _):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            defaultField.widthAnchor.constraint(equalToConstant: width - 32).isActive = true

        case .fillArea(_, let defaultValue, _):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            let box = makeMultilineBox(initialText: defaultValue, width: width - 32, height: 72)
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(box)

        case .fillPopup(_, let options, let defaultValue, _):
            let optsCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.options"))
            let box = makeMultilineBox(initialText: options.joined(separator: "\n"), width: width - 32, height: 72)
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.options"))
            stack.addArrangedSubview(optsCaption)
            stack.addArrangedSubview(box)

            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            defaultField.widthAnchor.constraint(equalToConstant: width - 32).isActive = true

        case .fillPart(_, let defaultOn, let content, _):
            let toggleRow = NSStackView()
            toggleRow.orientation = .horizontal
            toggleRow.alignment = .centerY
            toggleRow.spacing = 8
            includeByDefaultSwitch.controlSize = .small
            includeByDefaultSwitch.state = defaultOn ? .on : .off
            includeByDefaultSwitch.setAccessibilityLabel(loc.s("fillin.inspector.includeByDefault"))
            let toggleLabel = DevTypeTheme.makeLabel(
                loc.s("fillin.inspector.includeByDefault"),
                font: DevTypeTheme.font(11.5, .medium),
                color: DevTypeTheme.textPrimary
            )
            toggleLabel.setAccessibilityElement(false)
            toggleRow.addArrangedSubview(includeByDefaultSwitch)
            toggleRow.addArrangedSubview(toggleLabel)
            stack.addArrangedSubview(toggleRow)

            let contentCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.content"))
            let box = makeMultilineBox(initialText: content, width: width - 32, height: 76)
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.content"))
            stack.addArrangedSubview(contentCaption)
            stack.addArrangedSubview(box)

            validationLabel.translatesAutoresizingMaskIntoConstraints = false
            validationLabel.preferredMaxLayoutWidth = width - 32
            validationLabel.isHidden = true
            stack.addArrangedSubview(validationLabel)
        }

        // Remember last value toggle
        let rememberRow = NSStackView()
        rememberRow.orientation = .horizontal
        rememberRow.alignment = .centerY
        rememberRow.spacing = 8
        rememberLastValueSwitch.controlSize = .small
        rememberLastValueSwitch.state = initialToken.rememberLastValue ? .on : .off
        rememberLastValueSwitch.setAccessibilityLabel(loc.s("fillin.inspector.rememberLastValue"))
        rememberLastValueSwitch.identifier = NSUserInterfaceItemIdentifier("fillin.inspector.rememberLastValueSwitch")
        let rememberLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.inspector.rememberLastValue"),
            font: DevTypeTheme.font(11.5, .medium),
            color: DevTypeTheme.textPrimary
        )
        rememberLabel.setAccessibilityElement(false)
        rememberRow.addArrangedSubview(rememberLastValueSwitch)
        rememberRow.addArrangedSubview(rememberLabel)
        stack.addArrangedSubview(rememberRow)

        // Actions
        let buttonRow = NSStackView()
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 8
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let cancel = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancel.keyEquivalent = "\u{1b}"

        let apply = CapsuleButton(
            title: loc.s("fillin.inspector.apply"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(applyTapped)
        )
        apply.keyEquivalent = "\r"
        self.applyButton = apply

        buttonRow.addArrangedSubview(spacer)
        buttonRow.addArrangedSubview(cancel)
        buttonRow.addArrangedSubview(apply)
        stack.addArrangedSubview(buttonRow)
        buttonRow.widthAnchor.constraint(equalToConstant: width - 32).isActive = true

        root.addSubview(stack)
        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: width),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        view = root
        validateLive()
    }

    func textDidChange(_ notification: Notification) {
        validateLive()
    }

    func controlTextDidChange(_ notification: Notification) {
        validateLive()
    }

    private func validateLive() {
        let valid = isContentValid
        applyButton?.isEnabled = valid
        if case .fillPart = initialToken {
            validationLabel.isHidden = valid
            validationLabel.stringValue = valid ? "" : loc.s("fillin.inspector.invalidPartContent")
        }
    }

    @objc private func cancelTapped() {
        onCancel()
    }

    @objc func applyTapped() {
        applyChanges()
    }

    @discardableResult
    func applyChanges() -> Bool {
        guard isContentValid else {
            validateLive()
            return false
        }

        let name = nameField.stringValue
        let remember = rememberLastValueSwitch.state == .on
        let updated: FillInTokenKind
        switch initialToken {
        case .fillText:
            updated = .fillText(name: name, defaultValue: defaultField.stringValue, rememberLastValue: remember)
        case .fillArea:
            updated = .fillArea(name: name, defaultValue: multilineTextView.string, rememberLastValue: remember)
        case .fillPopup:
            let options = multilineTextView.string
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            updated = .fillPopup(
                name: name,
                options: options,
                defaultValue: defaultField.stringValue,
                rememberLastValue: remember
            )
        case .fillPart:
            let content = multilineTextView.string
            guard FillInBuilder.contentIsRepresentable(content) else {
                validateLive()
                return false
            }
            updated = .fillPart(
                name: name,
                defaultOn: includeByDefaultSwitch.state == .on,
                content: content,
                rememberLastValue: remember
            )
        }

        guard let rawMacro = try? updated.buildMacro() else {
            validateLive()
            return false
        }
        onApply(FillInTokenAttachment(token: updated, rawMacro: rawMacro))
        return true
    }

    private func makeMultilineBox(initialText: String, width: CGFloat, height: CGFloat) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.translatesAutoresizingMaskIntoConstraints = false
        container.layer?.cornerRadius = 8
        container.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = DevTypeTheme.hairline.cgColor

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        multilineTextView.string = initialText
        multilineTextView.isRichText = false
        multilineTextView.font = DevTypeTheme.font(12)
        multilineTextView.textColor = DevTypeTheme.textPrimary
        multilineTextView.backgroundColor = .clear
        multilineTextView.insertionPointColor = DevTypeTheme.accentBright
        multilineTextView.delegate = self
        multilineTextView.textContainerInset = NSSize(width: 5, height: 4)
        multilineTextView.minSize = NSSize(width: 0, height: 0)
        multilineTextView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        multilineTextView.isVerticallyResizable = true
        multilineTextView.isHorizontallyResizable = false
        multilineTextView.autoresizingMask = [.width]
        multilineTextView.textContainer?.containerSize = NSSize(
            width: max(120, width - 10),
            height: CGFloat.greatestFiniteMagnitude
        )
        multilineTextView.textContainer?.widthTracksTextView = true
        scroll.documentView = multilineTextView

        container.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            container.widthAnchor.constraint(equalToConstant: width),
            container.heightAnchor.constraint(equalToConstant: height)
        ])
        return container
    }

    private func headerTitle(for token: FillInTokenKind) -> String {
        switch token {
        case .fillText: return loc.s("fillin.inspector.text")
        case .fillArea: return loc.s("fillin.inspector.area")
        case .fillPopup: return loc.s("fillin.inspector.popup")
        case .fillPart: return loc.s("fillin.inspector.part")
        }
    }

    private func initialName(for token: FillInTokenKind) -> String {
        switch token {
        case .fillText(let name, _, _),
             .fillArea(let name, _, _),
             .fillPopup(let name, _, _, _),
             .fillPart(let name, _, _, _):
            return name
        }
    }
}
