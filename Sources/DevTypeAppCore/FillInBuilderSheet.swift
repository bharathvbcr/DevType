import AppKit
import ExpanderEngine

private final class FillInBuilderKeyablePanel: NSPanel {
    var saveHandler: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.keyCode == 36, event.modifierFlags.contains(.command) {
            saveHandler?()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

/// Visual Fill-In Builder sheet presented from `SnippetEditorSheet` to create or edit
/// `%filltext%`, `%fillarea%`, `%fillpopup%`, and `%fillpart%` tokens using `FillInBuilder`.
enum FillInBuilderSheet {
    static let panelSize = NSSize(width: 460, height: 470)

    private static var activePanel: NSPanel?
    private static var activeController: FillInBuilderController?
    private static var activeHost: NSWindow?

    static var isOpen: Bool { activePanel != nil }

    static func present(
        from hostWindow: NSWindow?,
        initial: FillInSpec = FillInSpec(),
        isEditing: Bool = false,
        loc: LocalizationManager = .shared,
        onSave: @escaping (String) -> Void
    ) {
        if activePanel != nil { return }

        let panel = FillInBuilderKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(panel)
        if hostWindow != nil {
            panel.level = .normal
            panel.isMovableByWindowBackground = false
        }

        let controller = FillInBuilderController(
            initial: initial,
            isEditing: isEditing,
            loc: loc,
            onSave: { token in
                dismiss()
                onSave(token)
            },
            onCancel: {
                dismiss()
            }
        )
        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)
        panel.saveHandler = { [weak controller] in
            controller?.saveFromKeyboard()
        }

        activePanel = panel
        activeController = controller
        activeHost = hostWindow

        if let hostWindow {
            hostWindow.beginSheet(panel, completionHandler: nil)
        } else {
            panel.center()
            WindowOrdering.makeKeyAndOrderFront(panel, context: "FillInBuilder")
            NSApp.activate(ignoringOtherApps: true)
        }
        DispatchQueue.main.async { controller.focusNameField() }
    }

    static func dismiss() {
        guard let panel = activePanel else { return }
        let controller = activeController
        let host = activeHost
        activePanel = nil
        activeController = nil
        activeHost = nil

        if let host, panel.isSheet {
            host.endSheet(panel)
        }
        panel.close()
        DispatchQueue.main.async { _ = controller }
    }
}

// MARK: - Controller

final class FillInBuilderController: NSViewController, NSTextFieldDelegate, NSTextViewDelegate {
    private let initialSpec: FillInSpec
    private let isEditing: Bool
    private let loc: LocalizationManager
    private let onSave: (String) -> Void
    private let onCancel: () -> Void

    private var selectedKind: FillInSpec.Kind

    let kindControl = NSSegmentedControl()
    let nameField = GlassTextField()
    let defaultTextField = GlassTextField()
    let defaultAreaView = NSTextView()
    let popupOptionsView = NSTextView()
    let popupDefaultField = GlassTextField()
    let partIncludeSwitch = NSSwitch()
    let partContentView = NSTextView()
    let warningLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(11, .medium),
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    let tokenPreviewLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.mono(11),
        color: DevTypeTheme.textSecondary
    )
    var cancelButton: CapsuleButton!
    var saveButton: CapsuleButton!

    private var textSection: NSView!
    private var areaSection: NSView!
    private var popupSection: NSView!
    private var partSection: NSView!

    init(
        initial: FillInSpec = FillInSpec(),
        isEditing: Bool = false,
        loc: LocalizationManager = .shared,
        onSave: @escaping (String) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.initialSpec = initial
        self.isEditing = isEditing
        self.loc = loc
        self.onSave = onSave
        self.onCancel = onCancel
        self.selectedKind = initial.kind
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
        glass.frame = NSRect(origin: .zero, size: FillInBuilderSheet.panelSize)
        let root = glass.contentView

        // Header
        let badge = IconBadgeView(symbol: "text.insert", tint: DevTypeTheme.accent, size: 32, pointSize: 14)
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s(isEditing ? "fillin.builder.editTitle" : "fillin.builder.title"),
            font: DevTypeTheme.font(14.5, .bold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.builder.subtitle"),
            font: DevTypeTheme.font(10.5),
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
        let kindCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.type"))
        kindControl.translatesAutoresizingMaskIntoConstraints = false
        kindControl.segmentCount = FillInSpec.Kind.allCases.count
        kindControl.setLabel(loc.s("fillin.builder.type.text"), forSegment: 0)
        kindControl.setLabel(loc.s("fillin.builder.type.area"), forSegment: 1)
        kindControl.setLabel(loc.s("fillin.builder.type.popup"), forSegment: 2)
        kindControl.setLabel(loc.s("fillin.builder.type.part"), forSegment: 3)
        kindControl.segmentStyle = .rounded
        kindControl.trackingMode = .selectOne
        kindControl.selectedSegment = FillInSpec.Kind.allCases.firstIndex(of: selectedKind) ?? 0
        kindControl.target = self
        kindControl.action = #selector(kindChanged)
        kindControl.setAccessibilityLabel(loc.s("fillin.builder.type"))

        root.addSubview(kindCaption)
        root.addSubview(kindControl)

        // Field Name
        let nameCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.name"))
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

        for section in [textSection!, areaSection!, popupSection!, partSection!] {
            section.translatesAutoresizingMaskIntoConstraints = false
            dynamicHost.addSubview(section)
            NSLayoutConstraint.activate([
                section.topAnchor.constraint(equalTo: dynamicHost.topAnchor),
                section.leadingAnchor.constraint(equalTo: dynamicHost.leadingAnchor),
                section.trailingAnchor.constraint(equalTo: dynamicHost.trailingAnchor),
                section.bottomAnchor.constraint(equalTo: dynamicHost.bottomAnchor),
            ])
        }

        // Token preview bar
        let previewBox = NSView()
        previewBox.wantsLayer = true
        previewBox.translatesAutoresizingMaskIntoConstraints = false
        previewBox.layer?.cornerRadius = 8
        previewBox.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        previewBox.layer?.borderWidth = 1
        previewBox.layer?.borderColor = DevTypeTheme.hairline.cgColor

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
            dynamicHost.bottomAnchor.constraint(equalTo: previewBox.topAnchor, constant: -12),

            previewBox.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 20),
            previewBox.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            previewBox.heightAnchor.constraint(equalToConstant: 32),
            previewBox.bottomAnchor.constraint(equalTo: hairline.topAnchor, constant: -12),

            tokenPreviewLabel.leadingAnchor.constraint(equalTo: previewBox.leadingAnchor, constant: 10),
            tokenPreviewLabel.trailingAnchor.constraint(equalTo: previewBox.trailingAnchor, constant: -10),
            tokenPreviewLabel.centerYAnchor.constraint(equalTo: previewBox.centerYAnchor),

            hairline.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -16),
            hairline.bottomAnchor.constraint(equalTo: cancelButton.topAnchor, constant: -12),

            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
            saveButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -16),
        ])

        view = glass
        applyKindVisibility()
        refreshState()
    }

    func focusNameField() {
        view.window?.makeFirstResponder(nameField)
    }

    func saveFromKeyboard() {
        if saveButton?.isEnabled == true {
            saveTapped()
        }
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
        }
        return FillInSpec(
            kind: selectedKind,
            name: nameField.stringValue,
            defaultValue: defaultVal,
            options: parsedOptions,
            includeByDefault: partIncludeSwitch.state == .on,
            content: partContentView.string
        )
    }

    // MARK: - Section builders

    private func makeTextSection() -> NSView {
        let container = NSView()
        let caption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.default"))
        defaultTextField.stringValue = initialSpec.kind == .text ? initialSpec.defaultValue : ""
        defaultTextField.placeholderString = loc.s("fillin.builder.default.placeholder")
        defaultTextField.delegate = self
        defaultTextField.setAccessibilityLabel(loc.s("fillin.builder.default"))

        container.addSubview(caption)
        container.addSubview(defaultTextField)
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: container.topAnchor),
            caption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            defaultTextField.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 4),
            defaultTextField.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            defaultTextField.trailingAnchor.constraint(equalTo: container.trailingAnchor),
        ])
        return container
    }

    private func makeAreaSection() -> NSView {
        let container = NSView()
        let caption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.default"))
        let box = makeTextViewBox(
            textView: defaultAreaView,
            initialText: initialSpec.kind == .area ? initialSpec.defaultValue : "",
            accessibilityLabel: loc.s("fillin.builder.default")
        )
        container.addSubview(caption)
        container.addSubview(box)
        NSLayoutConstraint.activate([
            caption.topAnchor.constraint(equalTo: container.topAnchor),
            caption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            box.topAnchor.constraint(equalTo: caption.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makePopupSection() -> NSView {
        let container = NSView()
        let optionsCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.options"))
        let box = makeTextViewBox(
            textView: popupOptionsView,
            initialText: initialSpec.options.joined(separator: "\n"),
            accessibilityLabel: loc.s("fillin.builder.options")
        )
        let defaultCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.default"))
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
            popupDefaultField.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makePartSection() -> NSView {
        let container = NSView()

        let toggleRow = NSView()
        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        let toggleLabel = DevTypeTheme.makeLabel(
            loc.s("fillin.builder.includeByDefault"),
            font: DevTypeTheme.font(12, .medium),
            color: DevTypeTheme.textPrimary
        )
        toggleLabel.translatesAutoresizingMaskIntoConstraints = false
        toggleLabel.setAccessibilityElement(false)

        partIncludeSwitch.translatesAutoresizingMaskIntoConstraints = false
        partIncludeSwitch.controlSize = .small
        partIncludeSwitch.state = initialSpec.includeByDefault ? .on : .off
        partIncludeSwitch.target = self
        partIncludeSwitch.action = #selector(partToggleChanged)
        partIncludeSwitch.setAccessibilityLabel(loc.s("fillin.builder.includeByDefault"))

        toggleRow.addSubview(toggleLabel)
        toggleRow.addSubview(partIncludeSwitch)

        let contentCaption = DevTypeTheme.makeFieldCaption(loc.s("fillin.builder.partContent"))
        let box = makeTextViewBox(
            textView: partContentView,
            initialText: initialSpec.content,
            accessibilityLabel: loc.s("fillin.builder.partContent")
        )

        warningLabel.translatesAutoresizingMaskIntoConstraints = false
        warningLabel.maximumNumberOfLines = 2
        warningLabel.lineBreakMode = .byWordWrapping
        warningLabel.preferredMaxLayoutWidth = FillInBuilderSheet.panelSize.width - 40
        warningLabel.isHidden = true

        container.addSubview(toggleRow)
        container.addSubview(contentCaption)
        container.addSubview(box)
        container.addSubview(warningLabel)

        NSLayoutConstraint.activate([
            toggleRow.topAnchor.constraint(equalTo: container.topAnchor),
            toggleRow.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            toggleRow.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            toggleRow.heightAnchor.constraint(equalToConstant: 24),
            toggleLabel.leadingAnchor.constraint(equalTo: toggleRow.leadingAnchor, constant: 2),
            toggleLabel.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),
            partIncludeSwitch.trailingAnchor.constraint(equalTo: toggleRow.trailingAnchor),
            partIncludeSwitch.centerYAnchor.constraint(equalTo: toggleRow.centerYAnchor),

            contentCaption.topAnchor.constraint(equalTo: toggleRow.bottomAnchor, constant: 8),
            contentCaption.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),

            box.topAnchor.constraint(equalTo: contentCaption.bottomAnchor, constant: 4),
            box.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            box.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            box.bottomAnchor.constraint(equalTo: warningLabel.topAnchor, constant: -6),

            warningLabel.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 2),
            warningLabel.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -2),
            warningLabel.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        return container
    }

    private func makeTextViewBox(
        textView: NSTextView,
        initialText: String,
        accessibilityLabel: String
    ) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.translatesAutoresizingMaskIntoConstraints = false
        box.layer?.cornerRadius = 10
        box.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.24).cgColor
        box.layer?.borderWidth = 1
        box.layer?.borderColor = DevTypeTheme.hairline.cgColor

        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        textView.string = initialText
        textView.isRichText = false
        textView.font = DevTypeTheme.font(12.5)
        textView.textColor = DevTypeTheme.textPrimary
        textView.backgroundColor = .clear
        textView.insertionPointColor = DevTypeTheme.accentBright
        textView.textContainerInset = NSSize(width: 6, height: 5)
        textView.delegate = self
        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.containerSize = NSSize(
            width: FillInBuilderSheet.panelSize.width - 52,
            height: CGFloat.greatestFiniteMagnitude
        )
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel(accessibilityLabel)

        scroll.documentView = textView
        box.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 3),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 3),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -3),
            scroll.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -3),
        ])
        return box
    }

    // MARK: - State & validation

    private func applyKindVisibility() {
        textSection.isHidden = selectedKind != .text
        areaSection.isHidden = selectedKind != .area
        popupSection.isHidden = selectedKind != .popup
        partSection.isHidden = selectedKind != .part
        updateKeyViewLoop()
    }

    private func updateKeyViewLoop() {
        var chain: [NSView] = [kindControl, nameField]
        switch selectedKind {
        case .text:
            chain.append(defaultTextField)
        case .area:
            chain.append(defaultAreaView)
        case .popup:
            chain.append(contentsOf: [popupOptionsView, popupDefaultField])
        case .part:
            chain.append(contentsOf: [partIncludeSwitch, partContentView])
        }
        chain.append(contentsOf: [cancelButton, saveButton])
        for index in chain.indices {
            chain[index].nextKeyView = chain[(index + 1) % chain.count]
        }
    }

    func refreshState() {
        let spec = currentSpec
        if spec.kind == .part, !FillInBuilder.contentIsRepresentable(spec.content) {
            let warning = loc.s(
                "fillin.builder.partWarning",
                FillInBuilder.reservedContentMarkers.joined(separator: ", ")
            )
            warningLabel.stringValue = warning
            warningLabel.isHidden = false
            saveButton.isEnabled = false
            tokenPreviewLabel.stringValue = warning
            tokenPreviewLabel.textColor = DevTypeTheme.accentBright
            return
        }

        warningLabel.stringValue = ""
        warningLabel.isHidden = true
        saveButton.isEnabled = true

        if let token = try? spec.buildToken() {
            tokenPreviewLabel.stringValue = token
            tokenPreviewLabel.textColor = DevTypeTheme.textSecondary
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

    @objc func saveTapped() {
        let spec = currentSpec
        guard let token = try? spec.buildToken() else {
            refreshState()
            return
        }
        onSave(token)
    }

    @objc func cancelTapped() {
        onCancel()
    }

    func controlTextDidChange(_ notification: Notification) {
        refreshState()
    }

    func textDidChange(_ notification: Notification) {
        refreshState()
    }
}
