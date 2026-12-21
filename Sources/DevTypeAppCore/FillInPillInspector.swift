import AppKit
import ExpanderEngine

/// Popover inspector attached to a visual fill-in pill in `SnippetEditorSheet`.
/// Uses `FillInBuilder` to regenerate the underlying `%fill...%` macro and validates
/// `%fillpart` content live via `FillInBuilder.contentIsRepresentable(_:)`.
final class FillInPillInspectorController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate, ThemeReactive {
    static let baseWidth: CGFloat = 300
    static let maxWidth: CGFloat = 420
    static let maxMultilineHeight: CGFloat = 120
    private static let horizontalInset: CGFloat = 16

    private let initialToken: FillInTokenKind
    private let loc: LocalizationManager
    private let onApply: (FillInTokenAttachment) -> Void
    private let onCancel: () -> Void

    let nameField = GlassTextField()
    let defaultField = GlassTextField()
    let multilineTextView = FormMultilineTextView()
    let includeByDefaultSwitch = NSSwitch()
    let validationLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    let validationAnnouncementCoordinator: VoiceOverAnnouncementCoordinator
    private(set) lazy var validationFeedback = InlineValidationFeedback(
        label: validationLabel,
        coordinator: validationAnnouncementCoordinator
    )

    private(set) var headerBadge: IconBadgeView?
    private(set) var headerTitleLabel: NSTextField?
    private(set) var includeByDefaultLabel: NSTextField?
    private(set) var multilineBoxContainer: ThemedSurfaceView?
    private(set) var cancelButton: CapsuleButton?
    private(set) var applyButton: CapsuleButton?

    private var rootWidthConstraint: NSLayoutConstraint?
    private var fieldWidthConstraints: [NSLayoutConstraint] = []
    private var multilineHeightConstraint: NSLayoutConstraint?
    private var baseMultilineHeight: CGFloat = 72

    init(
        token: FillInTokenKind,
        loc: LocalizationManager = .shared,
        validationAnnouncementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onApply: @escaping (FillInTokenAttachment) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialToken = token
        self.loc = loc
        self.validationAnnouncementCoordinator = validationAnnouncementCoordinator
        self.onApply = onApply
        self.onCancel = onCancel
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    static func scaledInspectorWidth(for snapshot: ThemeSnapshot) -> CGFloat {
        min(maxWidth, max(baseWidth, snapshot.scaled(baseWidth)))
    }

    static func scaledMultilineHeight(base: CGFloat, for snapshot: ThemeSnapshot) -> CGFloat {
        min(maxMultilineHeight, max(base, snapshot.scaled(base)))
    }

    var isContentValid: Bool {
        if case .fillPart = initialToken {
            return FillInBuilder.contentIsRepresentable(multilineTextView.string)
        }
        return true
    }

    /// Ordered focusable controls for this inspector's key-view loop.
    var focusableControls: [NSView] {
        var inputSection: [NSView] = [nameField]
        switch initialToken {
        case .fillText:
            inputSection.append(defaultField)
        case .fillArea:
            inputSection.append(multilineTextView)
        case .fillPopup:
            inputSection.append(multilineTextView)
            inputSection.append(defaultField)
        case .fillPart:
            inputSection.append(includeByDefaultSwitch)
            inputSection.append(multilineTextView)
        }
        let actionSection: [NSView] = [cancelButton, applyButton].compactMap { $0 }
        return inputSection + actionSection
    }

    override func loadView() {
        let initialSnapshot = ThemeEngine.shared.snapshot
        let width = Self.scaledInspectorWidth(for: initialSnapshot)
        let contentWidth = width - Self.horizontalInset * 2
        let root = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 220))
        root.translatesAutoresizingMaskIntoConstraints = false

        fieldWidthConstraints = []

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
        headerBadge = badge
        let titleLabel = DevTypeTheme.makeLabel(
            headerTitle(for: initialToken),
            style: .body,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerTitleLabel = titleLabel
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
        let nameWidth = nameField.widthAnchor.constraint(equalToConstant: contentWidth)
        nameWidth.isActive = true
        fieldWidthConstraints.append(nameWidth)

        // Type-specific fields
        switch initialToken {
        case .fillText(_, let defaultValue):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            let defWidth = defaultField.widthAnchor.constraint(equalToConstant: contentWidth)
            defWidth.isActive = true
            fieldWidthConstraints.append(defWidth)

        case .fillArea(_, let defaultValue):
            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            let box = makeMultilineBox(
                initialText: defaultValue,
                width: contentWidth,
                baseHeight: 72,
                accessibilityLabel: loc.s("fillin.inspector.default")
            )
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(box)

        case .fillPopup(_, let options, let defaultValue):
            let optsCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.options"))
            let box = makeMultilineBox(
                initialText: options.joined(separator: "\n"),
                width: contentWidth,
                baseHeight: 72,
                accessibilityLabel: loc.s("fillin.inspector.options")
            )
            stack.addArrangedSubview(optsCaption)
            stack.addArrangedSubview(box)

            let defCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.default"))
            defaultField.stringValue = defaultValue
            defaultField.delegate = self
            defaultField.setAccessibilityLabel(loc.s("fillin.inspector.default"))
            stack.addArrangedSubview(defCaption)
            stack.addArrangedSubview(defaultField)
            let defWidth = defaultField.widthAnchor.constraint(equalToConstant: contentWidth)
            defWidth.isActive = true
            fieldWidthConstraints.append(defWidth)

        case .fillPart(_, let defaultOn, let content):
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
            includeByDefaultLabel = toggleLabel
            toggleRow.addArrangedSubview(includeByDefaultSwitch)
            toggleRow.addArrangedSubview(toggleLabel)
            stack.addArrangedSubview(toggleRow)

            let contentCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.inspector.content"))
            let box = makeMultilineBox(
                initialText: content,
                width: contentWidth,
                baseHeight: 76,
                accessibilityLabel: loc.s("fillin.inspector.content")
            )
            stack.addArrangedSubview(contentCaption)
            stack.addArrangedSubview(box)

            validationLabel.translatesAutoresizingMaskIntoConstraints = false
            validationLabel.preferredMaxLayoutWidth = contentWidth
            validationLabel.isHidden = true
            stack.addArrangedSubview(validationLabel)
        }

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
        cancelButton = cancel

        let apply = CapsuleButton(
            title: loc.s("fillin.inspector.apply"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(applyTapped)
        )
        apply.keyEquivalent = "\r"
        applyButton = apply

        buttonRow.addArrangedSubview(spacer)
        buttonRow.addArrangedSubview(cancel)
        buttonRow.addArrangedSubview(apply)
        stack.addArrangedSubview(buttonRow)
        let buttonRowWidth = buttonRow.widthAnchor.constraint(equalToConstant: contentWidth)
        buttonRowWidth.isActive = true
        fieldWidthConstraints.append(buttonRowWidth)

        root.addSubview(stack)
        let rootWidth = root.widthAnchor.constraint(equalToConstant: width)
        rootWidthConstraint = rootWidth
        NSLayoutConstraint.activate([
            rootWidth,
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 14),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: Self.horizontalInset),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -Self.horizontalInset),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        view = root
        ThemeEngine.shared.register(self)
        validateLive()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        focusInitialField()
    }

    override func cancelOperation(_ sender: Any?) {
        cancelTapped()
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        var inputSection: [NSView] = [nameField]
        switch initialToken {
        case .fillText:
            inputSection.append(defaultField)
        case .fillArea:
            inputSection.append(multilineTextView)
        case .fillPopup:
            inputSection.append(multilineTextView)
            inputSection.append(defaultField)
        case .fillPart:
            inputSection.append(includeByDefaultSwitch)
            inputSection.append(multilineTextView)
        }
        let actionSection: [NSView] = [cancelButton, applyButton].compactMap { $0 }
        return keyViewLoopCoordinator.update(
            sections: [inputSection, actionSection],
            in: window ?? viewIfLoaded?.window,
            preferredInitialFirstResponder: nameField
        )
    }

    /// Rebuilds the closed key-view loop and focuses `nameField` when attached to a window.
    func focusInitialField() {
        let targetWindow = viewIfLoaded?.window
        _ = rebuildKeyViewLoop(in: targetWindow)
        if let targetWindow, nameField.window === targetWindow {
            targetWindow.makeFirstResponder(nameField)
        }
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let width = Self.scaledInspectorWidth(for: snapshot)
        let contentWidth = width - Self.horizontalInset * 2
        rootWidthConstraint?.constant = width
        for constraint in fieldWidthConstraints {
            constraint.constant = contentWidth
        }
        validationLabel.preferredMaxLayoutWidth = contentWidth
        if let multilineHeightConstraint {
            multilineHeightConstraint.constant = Self.scaledMultilineHeight(
                base: baseMultilineHeight,
                for: snapshot
            )
            multilineTextView.textContainer?.containerSize = NSSize(
                width: max(120, contentWidth - 10),
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        viewIfLoaded?.needsLayout = true
    }

    func textDidChange(_ notification: Notification) {
        validateLive()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTapped()
            return true
        }
        return ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }

    func controlTextDidChange(_ notification: Notification) {
        validateLive()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            cancelTapped()
            return true
        }
        return false
    }

    func validateLive() {
        let valid = isContentValid
        applyButton?.isEnabled = valid
        if case .fillPart = initialToken {
            if valid {
                validationFeedback.clear()
            } else {
                validationFeedback.showError(
                    loc.s("fillin.inspector.invalidPartContent"),
                    textColor: DevTypeTheme.accentBright,
                    priority: .high,
                    deduplicate: true,
                    announce: true
                )
            }
        }
        _ = rebuildKeyViewLoop()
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
        let updated: FillInTokenKind
        switch initialToken {
        case .fillText:
            updated = .fillText(name: name, defaultValue: defaultField.stringValue)
        case .fillArea:
            updated = .fillArea(name: name, defaultValue: multilineTextView.string)
        case .fillPopup:
            let options = multilineTextView.string
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            updated = .fillPopup(name: name, options: options, defaultValue: defaultField.stringValue)
        case .fillPart:
            let content = multilineTextView.string
            guard FillInBuilder.contentIsRepresentable(content) else {
                validateLive()
                return false
            }
            updated = .fillPart(
                name: name,
                defaultOn: includeByDefaultSwitch.state == .on,
                content: content
            )
        }

        guard let rawMacro = try? updated.buildMacro() else {
            validateLive()
            return false
        }
        onApply(FillInTokenAttachment(token: updated, rawMacro: rawMacro, loc: loc))
        return true
    }

    private func makeMultilineBox(
        initialText: String,
        width: CGFloat,
        baseHeight: CGFloat,
        accessibilityLabel: String
    ) -> NSView {
        baseMultilineHeight = baseHeight
        let container = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        container.translatesAutoresizingMaskIntoConstraints = false
        multilineBoxContainer = container

        let (scroll, _) = FormMultilineTextView.makeScrollableEditor(
            textView: multilineTextView,
            accessibilityLabel: accessibilityLabel,
            initialText: initialText,
            fontStyle: .footnote,
            textContainerInset: NSSize(width: 5, height: 4),
            initialContainerWidth: max(120, width - 10),
            delegate: self
        )

        container.addSubview(scroll)
        let boxWidth = container.widthAnchor.constraint(equalToConstant: width)
        let boxHeight = container.heightAnchor.constraint(
            equalToConstant: Self.scaledMultilineHeight(base: baseHeight, for: ThemeEngine.shared.snapshot)
        )
        fieldWidthConstraints.append(boxWidth)
        multilineHeightConstraint = boxHeight

        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: container.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -3),
            boxWidth,
            boxHeight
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
        case .fillText(let name, _),
             .fillArea(let name, _),
             .fillPopup(let name, _, _),
             .fillPart(let name, _, _):
            return name
        }
    }
}
