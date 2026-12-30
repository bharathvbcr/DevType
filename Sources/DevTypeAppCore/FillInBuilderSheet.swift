import AppKit
import ExpanderEngine

final class FillInBuilderKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Visual Fill-In Builder sheet presented from `SnippetEditorSheet` to create or edit
/// `%filltext%`, `%fillarea%`, `%fillpopup%`, and `%fillpart%` tokens using `FillInBuilder`.
enum FillInBuilderSheet {
    static let panelSize = NSSize(width: 460, height: 500)

    private static let presenter = ModalSheetPresenter(context: "FillInBuilder")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        initial: FillInSpec = FillInSpec(),
        isEditing: Bool = false,
        loc: LocalizationManager = .shared,
        onSave: @escaping (String) -> Void
    ) {
        if presenter.isOpen { return }

        let panel = FillInBuilderKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        panel.configureTitle(loc.s(isEditing ? "fillin.builder.editTitle" : "fillin.builder.title"))
        if hostWindow != nil {
            panel.level = .normal
            panel.isMovableByWindowBackground = false
        }

        let controller = FillInBuilderController(
            initial: initial,
            isEditing: isEditing,
            loc: loc,
            onSave: { token in
                presenter.dismiss {
                    onSave(token)
                }
            },
            onCancel: {
                presenter.requestCancel(loc: loc)
            }
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)
        panel.submitHandler = { [weak controller] in
            controller?.saveFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelTapped()
        }
        controller.updateKeyViewLoop(in: panel)

        presenter.present(window: panel, controller: controller, from: hostWindow) {
            DispatchQueue.main.async { controller.focusNameField() }
        }
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Controller

final class FillInBuilderController: AccessiblePanelController, NSTextFieldDelegate, NSTextViewDelegate, ModalSheetDirtyStateChecking {
    struct DynamicDefaultPreset: Equatable {
        let titleKey: String
        let token: String
    }

    static let dynamicDefaultPresets: [DynamicDefaultPreset] = [
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.dateIso", token: "{{date:iso}}"),
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.datePlus7d", token: "{{date:iso:+7d}}"),
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.clipboard", token: "{{clipboard}}"),
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.selection", token: "{{selection}}"),
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.uuid", token: "{{uuid}}"),
        DynamicDefaultPreset(titleKey: "fillin.builder.dynamic.calc", token: "{{calc:1+1}}")
    ]

    private let initialSpec: FillInSpec
    private var initialSnapshot: FillInSpec?
    private let isEditing: Bool
    private let loc: LocalizationManager
    private let defaultPreviewEvaluator: ((String) -> String)?
    private let onSave: (String) -> Void
    private let onCancel: () -> Void

    private var selectedKind: FillInSpec.Kind
    private var lastTextDefaultSelection: NSRange?

    let kindControl = DevTypeTheme.makeSegmentedControl()
    let nameField = GlassTextField()
    let defaultTextField = GlassTextField()
    let defaultAreaView = FormMultilineTextView()
    let popupOptionsView = FormMultilineTextView()
    let popupDefaultField = GlassTextField()
    let partIncludeSwitch = NSSwitch()
    let partContentView = FormMultilineTextView()
    let condBranchesView = FormMultilineTextView()
    let condDefaultField = GlassTextField()
    let dateFormatPopUp = DevTypeTheme.makePopUpButton()
    let dateFormatField = GlassTextField()
    let dateDefaultField = GlassTextField()
    let rememberLastValueSwitch = NSSwitch()
    let textResolvedDefaultLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let areaResolvedDefaultLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let dateResolvedDefaultLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    var textDynamicDefaultButton: NSButton!
    var areaDynamicDefaultButton: NSButton!
    let warningLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, weight: .medium,
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    let tokenPreviewLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2, family: .monospaced,
        color: DevTypeTheme.textSecondary
    )
    var cancelButton: CapsuleButton!
    var saveButton: CapsuleButton!

    private var textSection: NSView!
    private var areaSection: NSView!
    private var popupSection: NSView!
    private var partSection: NSView!
    private var conditionalSection: NSView!
    private var dateSection: NSView!
    private var areaBoxBottomToContainer: NSLayoutConstraint?
    private var areaBoxBottomToPreview: NSLayoutConstraint?
    private lazy var validationFeedback = InlineValidationFeedback(
        label: warningLabel,
        coordinator: announcementCoordinator
    )

    override var automaticallyFocusesOnAppear: Bool { false }

    override var preferredInitialFocusView: NSView? { nameField }

    override var keyViewLoopSections: [[NSView]] {
        guard cancelButton != nil, saveButton != nil else { return [] }
        return [
            [kindControl, nameField],
            [defaultTextField, textDynamicDefaultButton].compactMap { $0 },
            [defaultAreaView, areaDynamicDefaultButton].compactMap { $0 },
            [popupOptionsView, popupDefaultField],
            [partIncludeSwitch, partContentView],
            [condBranchesView, condDefaultField],
            [dateFormatPopUp, dateFormatField, dateDefaultField],
            [rememberLastValueSwitch],
            [cancelButton, saveButton]
        ]
    }

    init(
        initial: FillInSpec = FillInSpec(),
        isEditing: Bool = false,
        loc: LocalizationManager = .shared,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        defaultPreviewEvaluator: ((String) -> String)? = nil,
        onSave: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialSpec = initial
        self.isEditing = isEditing
        self.loc = loc
        self.defaultPreviewEvaluator = defaultPreviewEvaluator
        self.onSave = onSave
        self.onCancel = onCancel
        self.selectedKind = initial.kind
        super.init(announcementCoordinator: announcementCoordinator)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.panel,
            tint: DevTypeTheme.accent.withAlphaComponent(0.09),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: FillInBuilderSheet.panelSize)
        let root = glass.contentView

        // Header
        let badge = IconBadgeView(symbol: "text.insert", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s(isEditing ? "fillin.builder.editTitle" : "fillin.builder.title"),
            style: .subheadline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.builder.subtitle"),
            style: .micro,
            color: DevTypeTheme.textTertiary
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        let headerStack = NSStackView(views: [titleLabel, subtitleLabel])
        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 1
        headerStack.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(badge)
        root.addSubview(headerStack)

        // Kind selector
        let kindCaption = makeHiddenCaption(loc.s("fillin.builder.type"))
        kindControl.translatesAutoresizingMaskIntoConstraints = false
        kindControl.segmentCount = FillInSpec.Kind.allCases.count
        kindControl.setLabel(loc.s("fillin.builder.type.text"), forSegment: 0)
        kindControl.setLabel(loc.s("fillin.builder.type.area"), forSegment: 1)
        kindControl.setLabel(loc.s("fillin.builder.type.popup"), forSegment: 2)
        kindControl.setLabel(loc.s("fillin.builder.type.part"), forSegment: 3)
        kindControl.setLabel(loc.s("fillin.builder.type.conditional"), forSegment: 4)
        kindControl.setLabel(loc.s("fillin.builder.type.date"), forSegment: 5)
        kindControl.segmentStyle = .rounded
        kindControl.trackingMode = .selectOne
        kindControl.selectedSegment = FillInSpec.Kind.allCases.firstIndex(of: selectedKind) ?? 0
        kindControl.target = self
        kindControl.action = #selector(kindChanged)
        kindControl.setAccessibilityLabel(loc.s("fillin.builder.type"))

        root.addSubview(kindCaption)
        root.addSubview(kindControl)

        // Field Name
        let nameCaption = makeHiddenCaption(loc.s("fillin.builder.name"))
        nameField.stringValue = initialSpec.name
        nameField.placeholderString = loc.s("fillin.builder.name.placeholder")
        nameField.delegate = self
        nameField.setAccessibilityLabel(loc.s("fillin.builder.name"))

        root.addSubview(nameCaption)
        root.addSubview(nameField)

        // Dynamic sections (stacked in same frame, toggled via isHidden)
        let dynamicHost = NSView()
        dynamicHost.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(dynamicHost)

        textSection = makeTextSection()
        areaSection = makeAreaSection()
        popupSection = makePopupSection()
        partSection = makePartSection()
        conditionalSection = makeConditionalSection()
        dateSection = makeDateSection()

        for section in [textSection!, areaSection!, popupSection!, partSection!, conditionalSection!, dateSection!] {
            section.translatesAutoresizingMaskIntoConstraints = false
            dynamicHost.addSubview(section)
            NSLayoutConstraint.activate([
                section.topAnchor.constraint(equalTo: dynamicHost.topAnchor),
                section.leadingAnchor.constraint(equalTo: dynamicHost.leadingAnchor),
                section.trailingAnchor.constraint(equalTo: dynamicHost.trailingAnchor),
                section.bottomAnchor.constraint(equalTo: dynamicHost.bottomAnchor)
            ])
        }

        let rememberRow = NSView()
        rememberRow.translatesAutoresizingMaskIntoConstraints = false
        let rememberLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.builder.rememberLastValue"),
            style: .footnote, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        rememberLabel.translatesAutoresizingMaskIntoConstraints = false
        rememberLabel.dtSetAccessibilityElement(false)

        rememberLastValueSwitch.translatesAutoresizingMaskIntoConstraints = false
        rememberLastValueSwitch.controlSize = .small
        rememberLastValueSwitch.state = initialSpec.rememberLastValue ? .on : .off
        rememberLastValueSwitch.target = self
        rememberLastValueSwitch.action = #selector(rememberToggleChanged)
        rememberLastValueSwitch.toolTip = loc.s("fillin.builder.rememberLastValue.tooltip")
        rememberLastValueSwitch.setAccessibilityLabel(loc.s("fillin.builder.rememberLastValue"))
        rememberLastValueSwitch.identifier = NSUserInterfaceItemIdentifier("fillin.builder.rememberLastValueSwitch")

        rememberRow.addSubview(rememberLabel)
        rememberRow.addSubview(rememberLastValueSwitch)
        root.addSubview(rememberRow)

        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        warningLabel.maximumNumberOfLines = 2
        warningLabel.lineBreakMode = .byWordWrapping
        warningLabel.preferredMaxLayoutWidth = FillInBuilderSheet.panelSize.width - 40
        warningLabel.isHidden = true
        root.addSubview(warningLabel)

        // Token preview bar
        let previewBox = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 8,
            observesDisplayOptions: true
        )
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.identifier = NSUserInterfaceItemIdentifier("fillin.builder.previewBox")

        tokenPreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        tokenPreviewLabel.lineBreakMode = .byTruncatingTail
        tokenPreviewLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tokenPreviewLabel.setAccessibilityLabel(loc.s("fillin.builder.preview"))
        previewBox.addSubview(tokenPreviewLabel)
        root.addSubview(previewBox)

        // Footer
        let hairline = DevTypeTheme.makeHairline()
        root.addSubview(hairline)

        cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelButton.keyEquivalent = "\u{1b}"

        saveButton = CapsuleButton(
            title: loc.s(isEditing ? "fillin.builder.update" : "fillin.insert"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(saveTapped)
        )
        saveButton.keyEquivalent = "\r"

        root.addSubview(cancelButton)
        root.addSubview(saveButton)

        NSLayoutConstraint.activate([
            badge.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            headerStack.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerStack.centerYAnchor.constraint(equalTo: badge.centerYAnchor),
            headerStack.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -20),

            kindCaption.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            kindCaption.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            kindControl.topAnchor.constraint(equalTo: kindCaption.bottomAnchor, constant: 4),
            kindControl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            kindControl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            nameCaption.topAnchor.constraint(equalTo: kindControl.bottomAnchor, constant: 12),
            nameCaption.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            nameField.topAnchor.constraint(equalTo: nameCaption.bottomAnchor, constant: 4),
            nameField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            nameField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),

            dynamicHost.topAnchor.constraint(equalTo: nameField.bottomAnchor, constant: 12),
            dynamicHost.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            dynamicHost.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            dynamicHost.bottomAnchor.constraint(equalTo: rememberRow.topAnchor, constant: -10),

            rememberRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            rememberRow.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            rememberRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            rememberRow.bottomAnchor.constraint(equalTo: warningLabel.topAnchor, constant: -6),
            rememberLabel.leadingAnchor.constraint(equalTo: rememberRow.leadingAnchor, constant: 2),
            rememberLabel.centerYAnchor.constraint(equalTo: rememberRow.centerYAnchor),
            rememberLabel.trailingAnchor.constraint(lessThanOrEqualTo: rememberLastValueSwitch.leadingAnchor, constant: -10),
            rememberLastValueSwitch.trailingAnchor.constraint(equalTo: rememberRow.trailingAnchor),
            rememberLastValueSwitch.centerYAnchor.constraint(equalTo: rememberRow.centerYAnchor),

            warningLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 22),
            warningLabel.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -22),
            warningLabel.bottomAnchor.constraint(equalTo: previewBox.topAnchor, constant: -8),

            previewBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            previewBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            previewBox.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),
            previewBox.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),

            tokenPreviewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 10),
            tokenPreviewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -10),
            tokenPreviewLabel.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),
            tokenPreviewLabel.topAnchor.constraint(greaterThanOrEqualTo: previewBox.topAnchor, constant: 6),
            tokenPreviewLabel.bottomAnchor.constraint(lessThanOrEqualTo: previewBox.bottomAnchor, constant: -6),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancelButton.topAnchor, constant: -12),

            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            saveButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16)
        ])

        view = glass
        applyKindVisibility()
        refreshState()
        initialSnapshot = currentSpec
    }

    func focusNameField() {
        view.window?.makeFirstResponder(nameField)
    }

    func saveFromKeyboard() {
        if saveButton?.isEnabled == true {
            saveTapped()
            return
        }
        let activeError = warningLabel.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = activeError.isEmpty
            ? loc.s("fillin.builder.partWarning", FillInBuilder.reservedContentMarkers.joined(separator: ", "))
            : activeError
        announceImmediate(message, priority: .high, deduplicate: false)
        focusInvalidField()
    }

    private func focusInvalidField() {
        let target: NSView
        switch selectedKind {
        case .part:
            target = partContentView
        case .conditional:
            target = condBranchesView
        case .text, .area, .popup, .date:
            target = nameField
        }
        view.window?.makeFirstResponder(target)
    }

    var hasUnsavedChanges: Bool {
        guard isViewLoaded else { return false }
        return currentSpec != (initialSnapshot ?? initialSpec)
    }

    /// Current `FillInSpec` constructed from the form controls.
    var currentSpec: FillInSpec {
        let parsedOptions = popupOptionsView.string
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let defaultVal: String
        switch selectedKind {
        case .text: defaultVal = defaultTextField.stringValue
        case .area: defaultVal = defaultAreaView.string
        case .popup: defaultVal = popupDefaultField.stringValue
        case .part: defaultVal = ""
        case .conditional: defaultVal = condDefaultField.stringValue
        case .date: defaultVal = dateDefaultField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let parsedBranches = Self.parseBranches(from: condBranchesView.string)
        let rawDateFormat = dateFormatField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedDateFormat = rawDateFormat.isEmpty ? DateFormatLibrary.defaultFillDateFormat : rawDateFormat
        return FillInSpec(
            kind: selectedKind,
            name: nameField.stringValue,
            defaultValue: defaultVal,
            options: selectedKind == .conditional ? parsedBranches.map(\.label) : parsedOptions,
            includeByDefault: partIncludeSwitch.state == .on,
            content: partContentView.string,
            branches: parsedBranches,
            rememberLastValue: rememberLastValueSwitch.state == .on,
            dateFormat: resolvedDateFormat
        )
    }

    static func parseBranches(from text: String) -> [FillInBranch] {
        text
            .components(separatedBy: .newlines)
            .compactMap { rawLine -> FillInBranch? in
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                guard !trimmed.isEmpty else { return nil }
                if let colon = rawLine.firstIndex(of: ":") {
                    let label = rawLine[..<colon].trimmingCharacters(in: .whitespaces)
                    var content = String(rawLine[rawLine.index(after: colon)...])
                    if content.hasPrefix(" ") {
                        content.removeFirst()
                    }
                    guard !label.isEmpty else { return nil }
                    return FillInBranch(label: label, content: content)
                }
                return FillInBranch(label: trimmed, content: "")
            }
    }

    static func formatBranches(_ branches: [FillInBranch]) -> String {
        branches.map { branch in
            branch.content.isEmpty ? branch.label : "\(branch.label): \(branch.content)"
        }.joined(separator: "\n")
    }

    // MARK: - Section builders

    private func makeHiddenCaption(_ text: String) -> NSTextField {
        let caption = DevTypeTheme.makeFieldCaption(text)
        caption.dtSetAccessibilityElement(false)
        return caption
    }

    private func makeDynamicDefaultPickerButton(action: Selector, identifier: String) -> NSButton {
        let button = DevTypeTheme.makeButton(
            title: loc.s("fillin.builder.dynamic.insert"),
            target: self,
            action: action,
            style: .caption2,
            weight: .semibold
        )
        button.translatesAutoresizingMaskIntoConstraints = false
        button.bezelStyle = .rounded
        button.controlSize = .small
        button.image = DevTypeTheme.tintedSymbol(
            "sparkles",
            size: 11,
            weight: .semibold,
            color: DevTypeTheme.accentBright
        )
        button.imagePosition = .imageLeading
        button.toolTip = loc.s("fillin.builder.dynamic.tooltip")
        button.setAccessibilityLabel(loc.s("ax.fillin.builder.insertDynamicDefault"))
        button.identifier = NSUserInterfaceItemIdentifier(identifier)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        return button
    }

    private func configureResolvedDefaultLabel(_ label: NSTextField, identifier: String) {
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byTruncatingTail
        label.preferredMaxLayoutWidth = FillInBuilderSheet.panelSize.width - 44
        label.setAccessibilityLabel(loc.s("ax.fillin.builder.resolvedDefaultPreview"))
        label.identifier = NSUserInterfaceItemIdentifier(identifier)
        label.isHidden = true
    }

    private func makeTextSection() -> NSView {
        let container = NSView()
        let caption = makeHiddenCaption(loc.s("fillin.builder.default"))
        textDynamicDefaultButton = makeDynamicDefaultPickerButton(
            action: #selector(showTextDynamicDefaultMenu(_:)),
            identifier: "fillin.builder.textDynamicDefaultButton"
        )
        defaultTextField.stringValue = initialSpec.kind == .text ? initialSpec.defaultValue : ""
        defaultTextField.placeholderString = loc.s("fillin.builder.default.placeholder")
        defaultTextField.delegate = self
        defaultTextField.setAccessibilityLabel(loc.s("fillin.builder.default"))
        configureResolvedDefaultLabel(textResolvedDefaultLabel, identifier: "fillin.builder.textResolvedDefaultPreview")

        container.addSubview(caption)
        container.addSubview(textDynamicDefaultButton)
        container.addSubview(defaultTextField)
        container.addSubview(textResolvedDefaultLabel)
        NSLayoutConstraint.activate([
            caption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            caption.centerYAnchor.constraint(equalTo: textDynamicDefaultButton.centerYAnchor),
            caption.trailingAnchor.constraint(lessThanOrEqualTo: textDynamicDefaultButton.leadingAnchor, constant: -8),
            textDynamicDefaultButton.topAnchor.constraint(equalTo: container.topAnchor),
            textDynamicDefaultButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            defaultTextField.topAnchor.constraint(equalTo: textDynamicDefaultButton.bottomAnchor, constant: 4),
            defaultTextField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            defaultTextField.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            textResolvedDefaultLabel.topAnchor.constraint(equalTo: defaultTextField.bottomAnchor, constant: 6),
            textResolvedDefaultLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            textResolvedDefaultLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            textResolvedDefaultLabel.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        ])
        return container
    }

    private func makeAreaSection() -> NSView {
        let container = NSView()
        let caption = makeHiddenCaption(loc.s("fillin.builder.default"))
        areaDynamicDefaultButton = makeDynamicDefaultPickerButton(
            action: #selector(showAreaDynamicDefaultMenu(_:)),
            identifier: "fillin.builder.areaDynamicDefaultButton"
        )
        let box = makeTextViewBox(
            textView: defaultAreaView,
            initialText: initialSpec.kind == .area ? initialSpec.defaultValue : "",
            accessibilityLabel: loc.s("fillin.builder.default")
        )
        configureResolvedDefaultLabel(areaResolvedDefaultLabel, identifier: "fillin.builder.areaResolvedDefaultPreview")

        container.addSubview(caption)
        container.addSubview(areaDynamicDefaultButton)
        container.addSubview(box)
        container.addSubview(areaResolvedDefaultLabel)

        let bottomToContainer = box.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        let bottomToPreview = box.bottomAnchor.constraint(equalTo: areaResolvedDefaultLabel.topAnchor, constant: -6)
        areaBoxBottomToContainer = bottomToContainer
        areaBoxBottomToPreview = bottomToPreview

        NSLayoutConstraint.activate([
            caption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            caption.centerYAnchor.constraint(equalTo: areaDynamicDefaultButton.centerYAnchor),
            caption.trailingAnchor.constraint(lessThanOrEqualTo: areaDynamicDefaultButton.leadingAnchor, constant: -8),
            areaDynamicDefaultButton.topAnchor.constraint(equalTo: container.topAnchor),
            areaDynamicDefaultButton.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            box.topAnchor.constraint(equalTo: areaDynamicDefaultButton.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            bottomToContainer,

            areaResolvedDefaultLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            areaResolvedDefaultLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            areaResolvedDefaultLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makePopupSection() -> NSView {
        let container = NSView()
        let optionsCaption = makeHiddenCaption(loc.s("fillin.builder.options"))
        let box = makeTextViewBox(
            textView: popupOptionsView,
            initialText: initialSpec.options.joined(separator: "\n"),
            accessibilityLabel: loc.s("fillin.builder.options")
        )
        let defaultCaption = makeHiddenCaption(loc.s("fillin.builder.default"))
        popupDefaultField.stringValue = initialSpec.kind == .popup ? initialSpec.defaultValue : ""
        popupDefaultField.placeholderString = loc.s("fillin.builder.default.placeholder")
        popupDefaultField.delegate = self
        popupDefaultField.setAccessibilityLabel(loc.s("fillin.builder.default"))

        container.addSubview(optionsCaption)
        container.addSubview(box)
        container.addSubview(defaultCaption)
        container.addSubview(popupDefaultField)
        NSLayoutConstraint.activate([
            optionsCaption.topAnchor.constraint(equalTo: container.topAnchor),
            optionsCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            box.topAnchor.constraint(equalTo: optionsCaption.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: defaultCaption.topAnchor, constant: -10),

            defaultCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            defaultCaption.bottomAnchor.constraint(equalTo: popupDefaultField.topAnchor, constant: -4),
            popupDefaultField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            popupDefaultField.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            popupDefaultField.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makePartSection() -> NSView {
        let container = NSView()

        let toggleRow = NSView()
        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        let toggleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.builder.includeByDefault"),
            style: .footnote, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        toggleLabel.translatesAutoresizingMaskIntoConstraints = false
        toggleLabel.dtSetAccessibilityElement(false)

        partIncludeSwitch.translatesAutoresizingMaskIntoConstraints = false
        partIncludeSwitch.controlSize = .small
        partIncludeSwitch.state = initialSpec.includeByDefault ? .on : .off
        partIncludeSwitch.target = self
        partIncludeSwitch.action = #selector(partToggleChanged)
        partIncludeSwitch.setAccessibilityLabel(loc.s("fillin.builder.includeByDefault"))

        toggleRow.addSubview(toggleLabel)
        toggleRow.addSubview(partIncludeSwitch)

        let contentCaption = makeHiddenCaption(loc.s("fillin.builder.partContent"))
        let box = makeTextViewBox(
            textView: partContentView,
            initialText: initialSpec.content,
            accessibilityLabel: loc.s("fillin.builder.partContent")
        )

        container.addSubview(toggleRow)
        container.addSubview(contentCaption)
        container.addSubview(box)

        NSLayoutConstraint.activate([
            toggleRow.topAnchor.constraint(equalTo: container.topAnchor),
            toggleRow.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toggleRow.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toggleRow.heightAnchor.constraint(greaterThanOrEqualToConstant: 24),
            toggleLabel.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor, constant: 2),
            toggleLabel.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            toggleLabel.topAnchor.constraint(greaterThanOrEqualTo: toggleRow.topAnchor, constant: 2),
            toggleLabel.bottomAnchor.constraint(lessThanOrEqualTo: toggleRow.bottomAnchor, constant: -2),
            partIncludeSwitch.trailingAnchor.constraint(equalTo: toggleRow.trailingAnchor),
            partIncludeSwitch.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            partIncludeSwitch.topAnchor.constraint(greaterThanOrEqualTo: toggleRow.topAnchor),
            partIncludeSwitch.bottomAnchor.constraint(lessThanOrEqualTo: toggleRow.bottomAnchor),

            contentCaption.topAnchor.constraint(equalTo: toggleRow.bottomAnchor, constant: 8),
            contentCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),

            box.topAnchor.constraint(equalTo: contentCaption.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makeConditionalSection() -> NSView {
        let container = NSView()
        let branchesCaption = makeHiddenCaption(loc.s("fillin.builder.branches"))
        let box = makeTextViewBox(
            textView: condBranchesView,
            initialText: Self.formatBranches(initialSpec.branches),
            accessibilityLabel: loc.s("fillin.builder.branches")
        )
        let defaultCaption = makeHiddenCaption(loc.s("fillin.builder.defaultBranch"))
        condDefaultField.stringValue = initialSpec.kind == .conditional ? initialSpec.defaultValue : ""
        condDefaultField.placeholderString = loc.s("fillin.builder.default.placeholder")
        condDefaultField.delegate = self
        condDefaultField.setAccessibilityLabel(loc.s("fillin.builder.defaultBranch"))

        container.addSubview(branchesCaption)
        container.addSubview(box)
        container.addSubview(defaultCaption)
        container.addSubview(condDefaultField)
        NSLayoutConstraint.activate([
            branchesCaption.topAnchor.constraint(equalTo: container.topAnchor),
            branchesCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            box.topAnchor.constraint(equalTo: branchesCaption.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: defaultCaption.topAnchor, constant: -10),

            defaultCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            defaultCaption.bottomAnchor.constraint(equalTo: condDefaultField.topAnchor, constant: -4),
            condDefaultField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            condDefaultField.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            condDefaultField.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])
        return container
    }

    private func makeDateSection() -> NSView {
        let container = NSView()
        let formatCaption = makeHiddenCaption(loc.s("fillin.builder.dateFormat"))
        let initialFormat = initialSpec.dateFormat.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? DateFormatLibrary.defaultFillDateFormat
            : initialSpec.dateFormat

        dateFormatPopUp.translatesAutoresizingMaskIntoConstraints = false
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
        dateFormatPopUp.target = self
        dateFormatPopUp.action = #selector(dateFormatPresetChanged(_:))
        dateFormatPopUp.setAccessibilityLabel(loc.s("fillin.builder.dateFormat"))
        dateFormatPopUp.identifier = NSUserInterfaceItemIdentifier("fillin.builder.dateFormatPopUp")
        syncDateFormatPopUpSelection(for: initialFormat)

        dateFormatField.stringValue = initialFormat
        dateFormatField.placeholderString = loc.s("fillin.builder.dateFormat.placeholder")
        dateFormatField.delegate = self
        dateFormatField.setAccessibilityLabel(loc.s("fillin.builder.dateFormat"))
        dateFormatField.identifier = NSUserInterfaceItemIdentifier("fillin.builder.dateFormatField")

        let defaultCaption = makeHiddenCaption(loc.s("fillin.builder.dateDefault"))
        dateDefaultField.stringValue = initialSpec.kind == .date ? initialSpec.defaultValue : ""
        dateDefaultField.placeholderString = loc.s("fillin.builder.dateDefault.placeholder")
        dateDefaultField.delegate = self
        dateDefaultField.setAccessibilityLabel(loc.s("fillin.builder.dateDefault"))
        dateDefaultField.identifier = NSUserInterfaceItemIdentifier("fillin.builder.dateDefaultField")

        configureResolvedDefaultLabel(dateResolvedDefaultLabel, identifier: "fillin.builder.dateResolvedDefaultPreview")

        container.addSubview(formatCaption)
        container.addSubview(dateFormatPopUp)
        container.addSubview(dateFormatField)
        container.addSubview(defaultCaption)
        container.addSubview(dateDefaultField)
        container.addSubview(dateResolvedDefaultLabel)

        NSLayoutConstraint.activate([
            formatCaption.topAnchor.constraint(equalTo: container.topAnchor),
            formatCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            dateFormatPopUp.topAnchor.constraint(equalTo: formatCaption.bottomAnchor, constant: 4),
            dateFormatPopUp.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dateFormatPopUp.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            dateFormatField.topAnchor.constraint(equalTo: dateFormatPopUp.bottomAnchor, constant: 6),
            dateFormatField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dateFormatField.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            defaultCaption.topAnchor.constraint(equalTo: dateFormatField.bottomAnchor, constant: 10),
            defaultCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            dateDefaultField.topAnchor.constraint(equalTo: defaultCaption.bottomAnchor, constant: 4),
            dateDefaultField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            dateDefaultField.trailingAnchor.constraint(equalTo: container.trailingAnchor),

            dateResolvedDefaultLabel.topAnchor.constraint(equalTo: dateDefaultField.bottomAnchor, constant: 6),
            dateResolvedDefaultLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            dateResolvedDefaultLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            dateResolvedDefaultLabel.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor)
        ])
        return container
    }

    private func syncDateFormatPopUpSelection(for format: String) {
        let trimmed = format.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let index = DateFormatLibrary.presets.firstIndex(where: { $0.id == trimmed }) {
            dateFormatPopUp.selectItem(at: index)
        } else {
            dateFormatPopUp.selectItem(at: DateFormatLibrary.presets.count)
        }
    }

    private func makeTextViewBox(
        textView: FormMultilineTextView,
        initialText: String,
        accessibilityLabel: String
    ) -> NSView {
        let box = ThemedSurfaceView(
            background: { DevTypeTheme.editorWellBackground },
            border: { DevTypeTheme.hairline },
            borderWidth: 1,
            cornerRadius: 10,
            observesDisplayOptions: true
        )
        box.translatesAutoresizingMaskIntoConstraints = false

        let (scroll, _) = FormMultilineTextView.makeScrollableEditor(
            textView: textView,
            accessibilityLabel: accessibilityLabel,
            initialText: initialText,
            fontStyle: .callout,
            textContainerInset: NSSize(width: 6, height: 5),
            initialContainerWidth: FillInBuilderSheet.panelSize.width - 52,
            delegate: self
        )

        box.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -3)
        ])
        return box
    }

    // MARK: - State & validation

    private func applyKindVisibility() {
        setViewVisibility(textSection, isHidden: selectedKind != .text)
        setViewVisibility(areaSection, isHidden: selectedKind != .area)
        setViewVisibility(popupSection, isHidden: selectedKind != .popup)
        setViewVisibility(partSection, isHidden: selectedKind != .part)
        setViewVisibility(conditionalSection, isHidden: selectedKind != .conditional)
        setViewVisibility(dateSection, isHidden: selectedKind != .date)
        updateKeyViewLoop()
    }

    @discardableResult
    func updateKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        rebuildKeyViewLoop(in: window)
    }

    func refreshState() {
        let spec = currentSpec
        refreshResolvedDefaultPreview()
        let hasReservedMarker: Bool
        switch spec.kind {
        case .part:
            hasReservedMarker = !FillInBuilder.contentIsRepresentable(spec.content)
        case .conditional:
            hasReservedMarker = spec.branches.contains { !FillInBuilder.contentIsRepresentable($0.content) }
        case .text, .area, .popup, .date:
            hasReservedMarker = false
        }
        if hasReservedMarker {
            let warning = loc.s(
                "fillin.builder.partWarning",
                FillInBuilder.reservedContentMarkers.joined(separator: ", ")
            )
            validationFeedback.showError(warning, priority: .high, deduplicate: true)
            setControlEnabled(saveButton, isEnabled: false)
            tokenPreviewLabel.stringValue = warning
            tokenPreviewLabel.textColor = DevTypeTheme.accentBright
            updateKeyViewLoop()
            return
        }

        validationFeedback.clear()
        setControlEnabled(saveButton, isEnabled: true)
        updateKeyViewLoop()

        if let token = try? spec.buildToken() {
            tokenPreviewLabel.stringValue = token
            tokenPreviewLabel.textColor = DevTypeTheme.textSecondary
        }
    }

    private func evaluateDynamicDefaultPreview(_ raw: String) -> String {
        if let defaultPreviewEvaluator {
            return defaultPreviewEvaluator(raw)
        }
        let clipboard = PasteboardBroker.shared.readUserClipboardString() ?? ""
        return MacroRenderer.evaluateDefaultValue(raw, clipboardText: clipboard)
    }

    private func refreshResolvedDefaultPreview() {
        let textDefault = defaultTextField.stringValue
        if selectedKind == .text, MacroRenderer.containsDynamicDefault(textDefault) {
            let resolved = evaluateDynamicDefaultPreview(textDefault)
            textResolvedDefaultLabel.stringValue = loc.s("fillin.builder.resolvedPreview", resolved)
            textResolvedDefaultLabel.isHidden = false
        } else {
            textResolvedDefaultLabel.stringValue = ""
            textResolvedDefaultLabel.isHidden = true
        }

        let areaDefault = defaultAreaView.string
        if selectedKind == .area, MacroRenderer.containsDynamicDefault(areaDefault) {
            let resolved = evaluateDynamicDefaultPreview(areaDefault)
            areaResolvedDefaultLabel.stringValue = loc.s("fillin.builder.resolvedPreview", resolved)
            areaResolvedDefaultLabel.isHidden = false
            areaBoxBottomToContainer?.isActive = false
            areaBoxBottomToPreview?.isActive = true
        } else {
            areaResolvedDefaultLabel.stringValue = ""
            areaResolvedDefaultLabel.isHidden = true
            areaBoxBottomToPreview?.isActive = false
            areaBoxBottomToContainer?.isActive = true
        }

        if selectedKind == .date {
            let format = dateFormatField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let defaultSpec = dateDefaultField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let parsedDefault = DateFormatLibrary.parseFillDateDefault(defaultSpec, format: format)
            if parsedDefault == nil, !defaultSpec.isEmpty {
                dateResolvedDefaultLabel.stringValue = loc.s("fillin.builder.dateDefault.unreadable")
            } else {
                let formatted = DateFormatLibrary.formatFillDate(parsedDefault ?? Date(), format: format)
                dateResolvedDefaultLabel.stringValue = loc.s("fillin.builder.resolvedPreview", formatted)
            }
            dateResolvedDefaultLabel.isHidden = false
        } else {
            dateResolvedDefaultLabel.stringValue = ""
            dateResolvedDefaultLabel.isHidden = true
        }
    }

    private func makeDynamicDefaultMenu(targetAction: Selector) -> NSMenu {
        let menu = NSMenu()
        for preset in Self.dynamicDefaultPresets {
            let title = "\(loc.s(preset.titleKey)) — \(preset.token)"
            let item = NSMenuItem(title: title, action: targetAction, keyEquivalent: "")
            item.target = self
            item.representedObject = preset.token
            menu.addItem(item)
        }
        return menu
    }

    @objc private func showTextDynamicDefaultMenu(_ sender: NSButton) {
        if let editor = defaultTextField.currentEditor() as? NSTextView {
            lastTextDefaultSelection = editor.selectedRange()
        }
        let menu = makeDynamicDefaultMenu(targetAction: #selector(insertTextDynamicDefaultFromMenu(_:)))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func showAreaDynamicDefaultMenu(_ sender: NSButton) {
        let menu = makeDynamicDefaultMenu(targetAction: #selector(insertAreaDynamicDefaultFromMenu(_:)))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }

    @objc private func insertTextDynamicDefaultFromMenu(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        insertDynamicDefaultToken(token, for: .text)
    }

    @objc private func insertAreaDynamicDefaultFromMenu(_ sender: NSMenuItem) {
        guard let token = sender.representedObject as? String else { return }
        insertDynamicDefaultToken(token, for: .area)
    }

    func insertDynamicDefaultToken(_ token: String, for kind: FillInSpec.Kind) {
        switch kind {
        case .text:
            let currentText = defaultTextField.stringValue as NSString
            let requestedRange: NSRange
            if let editor = defaultTextField.currentEditor() as? NSTextView {
                requestedRange = editor.selectedRange()
            } else if let saved = lastTextDefaultSelection {
                requestedRange = saved
            } else {
                requestedRange = NSRange(location: currentText.length, length: 0)
            }
            let clampedLocation = min(max(0, requestedRange.location), currentText.length)
            let clampedLength = min(max(0, requestedRange.length), currentText.length - clampedLocation)
            let safeRange = NSRange(location: clampedLocation, length: clampedLength)
            let updated = currentText.replacingCharacters(in: safeRange, with: token)
            defaultTextField.stringValue = updated
            let newCaret = clampedLocation + (token as NSString).length
            lastTextDefaultSelection = NSRange(location: newCaret, length: 0)
            if let window = view.window {
                window.makeFirstResponder(defaultTextField)
                if let editor = defaultTextField.currentEditor() as? NSTextView {
                    editor.setSelectedRange(NSRange(location: newCaret, length: 0))
                }
            }
            refreshState()
        case .area:
            let currentLength = (defaultAreaView.string as NSString).length
            let selected = defaultAreaView.selectedRange()
            let clampedLocation = min(max(0, selected.location), currentLength)
            let clampedLength = min(max(0, selected.length), currentLength - clampedLocation)
            let safeRange = NSRange(location: clampedLocation, length: clampedLength)
            defaultAreaView.insertText(token, replacementRange: safeRange)
            defaultAreaView.didChangeText()
            view.window?.makeFirstResponder(defaultAreaView)
            let updatedLength = (defaultAreaView.string as NSString).length
            let newCaret = min(clampedLocation + (token as NSString).length, updatedLength)
            defaultAreaView.setSelectedRange(NSRange(location: max(0, newCaret), length: 0))
            refreshState()
        case .popup, .part, .conditional, .date:
            break
        }
    }

    // MARK: - Actions & delegates

    @objc private func kindChanged() {
        let index = kindControl.selectedSegment
        guard index >= 0, index < FillInSpec.Kind.allCases.count else { return }
        selectedKind = FillInSpec.Kind.allCases[index]
        applyKindVisibility()
        refreshState()
    }

    @objc private func partToggleChanged() {
        refreshState()
    }

    @objc private func rememberToggleChanged() {
        refreshState()
    }

    @objc private func dateFormatPresetChanged(_ sender: NSPopUpButton) {
        if let presetID = sender.selectedItem?.representedObject as? String {
            dateFormatField.stringValue = presetID
        }
        refreshState()
    }

    @objc func saveTapped() {
        let spec = currentSpec
        guard let token = try? spec.buildToken() else {
            validationFeedback.coordinator.reset(clearHistory: true)
            refreshState()
            return
        }
        onSave(token)
    }

    @objc func cancelTapped() {
        onCancel()
    }

    func controlTextDidChange(_ notification: Notification) {
        if let field = notification.object as? NSTextField {
            if field === defaultTextField,
               let editor = field.currentEditor() as? NSTextView {
                lastTextDefaultSelection = editor.selectedRange()
            } else if field === dateFormatField {
                syncDateFormatPopUpSelection(for: field.stringValue)
            }
        }
        refreshState()
    }

    func textDidChange(_ notification: Notification) {
        refreshState()
    }

    func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        ModalSheetKeyboardPolicy.handleFormTextViewTabCommand(commandSelector, in: textView)
    }
}
