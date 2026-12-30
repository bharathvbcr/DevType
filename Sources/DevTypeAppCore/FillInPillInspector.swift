import AppKit
import ExpanderEngine

final class FillInPillInspectorKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Modal sub-sheet inspector for editing a `%fill...%` macro inside `SnippetEditorSheet`.
/// Uses `FillInBuilder` to regenerate the underlying `%fill...%` macro and validates
/// `%fillpart` content live via `FillInBuilder.contentIsRepresentable(_:)`, announcing
/// validation errors through `InlineValidationFeedback` and `VoiceOverAnnouncementCoordinator`.
final class FillInPillInspectorController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate, ThemeReactive {
    static let baseWidth: CGFloat = 340
    static let maxWidth: CGFloat = 460

    private let initialToken: FillInTokenKind
    private let loc: LocalizationManager
    private let onApply: (FillInTokenAttachment) -> Void
    private let onCancel: () -> Void

    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    let announcementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) var validationFeedback: InlineValidationFeedback?

    let nameField = GlassTextField()
    let defaultField = GlassTextField()
    let dateFormatPopUp = DevTypeTheme.makePopUpButton()
    let dateFormatField = GlassTextField()
    let multilineTextView = FormMultilineTextView()
    let includeByDefaultSwitch = NSSwitch()
    let rememberLastValueSwitch = NSSwitch()
    let validationLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.accentBright,
        wrapping: true
    )

    private(set) var cancelButton: CapsuleButton?
    private(set) var applyButton: CapsuleButton?
    private var contentWidthConstraint: NSLayoutConstraint?
    private var multilineHeightConstraint: NSLayoutConstraint?
    private var baseMultilineHeight: CGFloat = 76

    var sheetTitle: String {
        headerTitle(for: initialToken)
    }

    init(
        token: FillInTokenKind,
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onApply: @escaping (FillInTokenAttachment) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialToken = token
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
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

    var keyViewLoopSections: [[NSView]] {
        var sections: [[NSView]] = [[nameField]]
        switch initialToken {
        case .fillText:
            sections.append([defaultField])
        case .fillArea:
            sections.append([multilineTextView])
        case .fillPopup:
            sections.append([multilineTextView, defaultField])
        case .fillDate:
            sections.append([dateFormatPopUp, dateFormatField, defaultField])
        case .fillPart:
            sections.append([includeByDefaultSwitch, multilineTextView])
        }
        sections.append([cancelButton, applyButton].compactMap { $0 })
        return sections
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: keyViewLoopSections,
            in: targetWindow,
            preferredInitialFirstResponder: nameField
        )
    }

    func focusNameField() {
        guard isViewLoaded, let window = view.window else { return }
        window.makeFirstResponder(nameField)
    }

    override func loadView() {
        let initialSnapshot = ThemeEngine.shared.snapshot
        let targetWidth = Self.resolvedWidth(for: initialSnapshot)

        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(x: 0, y: 0, width: targetWidth, height: 240)
        let root = glass.contentView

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
            style: .body,
            weight: .bold,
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
        nameField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        // Type-specific fields
        switch initialToken {
        case .fillText(_, let defaultValue, _):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            defaultField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        case .fillArea(_, let defaultValue, _):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            let box = makeMultilineBox(initialText: defaultValue, baseHeight: 72, snapshot: initialSnapshot)
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        case .fillPopup(_, let options, let defaultValue, _):
            let optsCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.options"))
            let box = makeMultilineBox(
                initialText: options.joined(separator: "\n"),
                baseHeight: 72,
                snapshot: initialSnapshot
            )
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.options"))
            stack.addArrangedSubview(optsCaption)
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            defaultField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        case .fillDate(_, let format, let defaultValue, _):
            let formatCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.dateFormat"))
            configureDateFormatPopUp(selecting: format)
            dateFormatPopUp.translatesAutoresizingMaskIntoConstraints = false
            dateFormatPopUp.target = self
            dateFormatPopUp.action = #selector(dateFormatPresetChanged(_:))
            dateFormatPopUp.setAccessibilityLabel(loc.s("fillin.inspector.dateFormat"))
            dateFormatPopUp.identifier = NSUserInterfaceItemIdentifier("fillin.inspector.dateFormatPopUp")
            stack.addArrangedSubview(formatCaption)
            stack.addArrangedSubview(dateFormatPopUp)
            dateFormatPopUp.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            dateFormatField.stringValue = format
            dateFormatField.placeholderString = loc.s("fillin.builder.dateFormat.placeholder")
            dateFormatField.delegate = self
            dateFormatField.setAccessibilityLabel(loc.s("fillin.inspector.dateFormat"))
            dateFormatField.identifier = NSUserInterfaceItemIdentifier("fillin.inspector.dateFormatField")
            stack.addArrangedSubview(dateFormatField)
            dateFormatField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.dateDefault"))
            defaultField.stringValue = defaultValue
            defaultField.placeholderString = loc.s("fillin.builder.dateDefault.placeholder")
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.builder.dateDefault"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            defaultField.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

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
                style: .caption,
                weight: .medium,
                color: DevTypeTheme.textPrimary
            )
            toggleLabel.dtSetAccessibilityElement(false)
            toggleRow.addArrangedSubview(includeByDefaultSwitch)
            toggleRow.addArrangedSubview(toggleLabel)
            stack.addArrangedSubview(toggleRow)

            let contentCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.content"))
            let box = makeMultilineBox(initialText: content, baseHeight: 76, snapshot: initialSnapshot)
            multilineTextView.setAccessibilityLabel(loc.s("fillin.inspector.content"))
            stack.addArrangedSubview(contentCaption)
            stack.addArrangedSubview(box)
            box.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

            validationLabel.translatesAutoresizingMaskIntoConstraints = false
            validationLabel.preferredMaxLayoutWidth = targetWidth - 32
            validationLabel.isHidden = true
            stack.addArrangedSubview(validationLabel)
            validationLabel.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }

        validationFeedback = InlineValidationFeedback(
            label: validationLabel,
            coordinator: announcementCoordinator,
            hidesWhenCleared: true
        )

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
            style: .caption,
            weight: .medium,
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
        self.cancelButton = cancel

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
        buttonRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        root.addSubview(stack)
        let widthConstraint = root.widthAnchor.constraint(equalToConstant: targetWidth)
        contentWidthConstraint = widthConstraint
        NSLayoutConstraint.activate([
            widthConstraint,
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 16),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        view = glass
        ThemeEngine.shared.register(self, applyImmediately: false)
        validateLive(announce: false)
        rebuildKeyViewLoop()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        rebuildKeyViewLoop()
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let targetWidth = Self.resolvedWidth(for: snapshot)
        contentWidthConstraint?.constant = targetWidth
        multilineHeightConstraint?.constant = max(baseMultilineHeight, snapshot.scaled(baseMultilineHeight))
        validationLabel.preferredMaxLayoutWidth = targetWidth - 32
        multilineTextView.font = snapshot.font(for: .footnote)
        multilineTextView.textContainer?.containerSize = NSSize(
            width: max(120, targetWidth - 42),
            height: CGFloat.greatestFiniteMagnitude
        )
        resizeSheetWindowIfNeeded()
    }

    func textDidChange(_ notification: Notification) {
        validateLive(announce: true)
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField, field === dateFormatField {
            syncDateFormatPopUpSelection(for: field.stringValue)
        }
        validateLive(announce: true)
    }

    @objc private func dateFormatPresetChanged(_ sender: NSPopUpButton) {
        if let presetID = sender.selectedItem?.representedObject as? String {
            dateFormatField.stringValue = presetID
        }
        validateLive(announce: false)
    }

    private func configureDateFormatPopUp(selecting format: String) {
        dateFormatPopUp.removeAllItems()
        for preset in DateFormatLibrary.presets {
            let item = NSMenuItem(
                title: "\(preset.title) — \(DateFormatLibrary.example(for: preset))",
                action: nil,
                keyEquivalent: ""
            )
            item.representedObject = preset.id
            dateFormatPopUp.menu?.addItem(item)
        }
        let customItem = NSMenuItem(
            title: loc.s("fillin.builder.dateFormat.custom"),
            action: nil,
            keyEquivalent: ""
        )
        customItem.representedObject = nil
        dateFormatPopUp.menu?.addItem(customItem)
        syncDateFormatPopUpSelection(for: format)
    }

    private func syncDateFormatPopUpSelection(for format: String) {
        let trimmed = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let index = DateFormatLibrary.presets.firstIndex(where: { $0.id == trimmed }) {
            dateFormatPopUp.selectItem(at: index)
        } else {
            dateFormatPopUp.selectItem(at: DateFormatLibrary.presets.count)
        }
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTapped()
            return true
        }
        return ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }

    override func cancelOperation(_ sender: Any?) {
        cancelTapped()
    }

    private func validateLive(announce: Bool = true, forceAnnounce: Bool = false) {
        let valid = isContentValid
        let previousEnabled = applyButton?.isEnabled
        let previousHidden = validationLabel.isHidden
        applyButton?.isEnabled = valid

        if case .fillPart = initialToken {
            if valid {
                validationFeedback?.clear()
            } else {
                validationFeedback?.showError(
                    loc.s("fillin.inspector.invalidPartContent"),
                    textColor: DevTypeTheme.accentBright,
                    priority: .high,
                    deduplicate: !forceAnnounce,
                    announce: announce
                )
            }
        }

        if previousEnabled != valid {
            rebuildKeyViewLoop()
        }
        if previousHidden != validationLabel.isHidden {
            resizeSheetWindowIfNeeded()
        }
    }

    private func resizeSheetWindowIfNeeded() {
        guard isViewLoaded else { return }
        view.layoutSubtreeIfNeeded()
        if let window = view.window {
            let fitting = view.fittingSize
            if fitting.width > 0, fitting.height > 0 {
                window.setContentSize(fitting)
            }
        }
    }

    @objc func cancelTapped() {
        onCancel()
    }

    @objc func applyTapped() {
        applyChanges()
    }

    @discardableResult
    func applyChanges() -> Bool {
        guard isContentValid else {
            validateLive(announce: true, forceAnnounce: true)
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
        case .fillDate:
            let trimmedFormat = dateFormatField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            updated = .fillDate(
                name: name,
                format: trimmedFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : trimmedFormat,
                defaultValue: defaultField.stringValue,
                rememberLastValue: remember
            )
        case .fillPart:
            let content = multilineTextView.string
            guard FillInBuilder.contentIsRepresentable(content) else {
                validateLive(announce: true, forceAnnounce: true)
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
            validateLive(announce: true, forceAnnounce: true)
            return false
        }
        onApply(FillInTokenAttachment(token: updated, rawMacro: rawMacro))
        return true
    }

    private func makeMultilineBox(
        initialText: String,
        baseHeight: CGFloat,
        snapshot: ThemeSnapshot
    ) -> NSView {
        baseMultilineHeight = baseHeight
        let targetWidth = Self.resolvedWidth(for: snapshot)

        let container = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        container.translatesAutoresizingMaskIntoConstraints = false

        let (scroll, _) = FormMultilineTextView.makeScrollableEditor(
            textView: multilineTextView,
            accessibilityLabel: "",
            initialText: initialText,
            fontStyle: .footnote,
            fontFamily: .system,
            textContainerInset: NSSize(width: 5, height: 4),
            initialContainerWidth: max(120, targetWidth - 42),
            delegate: self
        )

        container.addSubview(scroll)
        let heightConstraint = container.heightAnchor.constraint(
            equalToConstant: max(baseHeight, snapshot.scaled(baseHeight))
        )
        multilineHeightConstraint = heightConstraint
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            heightConstraint
        ])
        return container
    }

    private static func resolvedWidth(for snapshot: ThemeSnapshot) -> CGFloat {
        min(max(baseWidth, snapshot.scaled(baseWidth)), maxWidth)
    }

    private func headerTitle(for token: FillInTokenKind) -> String {
        token.localizedTypeName(using: loc)
    }

    private func initialName(for token: FillInTokenKind) -> String {
        token.rawName
    }
}
