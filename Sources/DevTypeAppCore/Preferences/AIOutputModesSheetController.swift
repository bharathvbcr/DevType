import AppKit
import ExpanderEngine

// MARK: - Output mode categories & filtering

/// Filter pills shown in `AIOutputModesSheetController`.
enum AIOutputModeCategory: Int, CaseIterable {
    case all = 0
    case writing = 1
    case code = 2
    case formatAndTranslate = 3

    /// Exhaustive mapping of every `AITransformKind` into one of the three user-facing groups.
    static func category(for kind: AITransformKind) -> AIOutputModeCategory {
        switch kind {
        case .proofread, .rewrite, .paraphrase, .expand, .condense, .mergeRewrite,
             .formal, .friendly, .bulletize, .promptEnhance, .custom:
            return .writing
        case .explainCode, .generateDocstring, .fixCode, .toJson, .generateUnitTests,
             .gitCommitMessage, .explainRegex, .sqlQuery:
            return .code
        case .removeMarkdown, .toMarkdown, .toTable, .translate, .translateTelugu,
             .translateHindi:
            return .formatAndTranslate
        }
    }

    func matches(_ kind: AITransformKind) -> Bool {
        switch self {
        case .all:
            return true
        case .writing, .code, .formatAndTranslate:
            return Self.category(for: kind) == self
        }
    }

    func title(totalCount: Int, loc: LocalizationManager) -> String {
        switch self {
        case .all:
            return loc.s("prefs.ai.output.category.all", totalCount)
        case .writing:
            return loc.s("prefs.ai.output.category.writing")
        case .code:
            return loc.s("prefs.ai.output.category.code")
        case .formatAndTranslate:
            return loc.s("prefs.ai.output.category.formatTranslate")
        }
    }
}

/// Pure filtering logic for the searchable output-mode sheet.
enum AIOutputModesFilter {
    static func filter(
        actions: [AITransformKind] = AITransformKind.builtInPalette,
        category: AIOutputModeCategory,
        query: String,
        localize: (String) -> String
    ) -> [AITransformKind] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return actions.filter { kind in
            guard category.matches(kind) else { return false }
            guard !trimmed.isEmpty else { return true }
            let title = localize(kind.localizationKey)
            return title.localizedCaseInsensitiveContains(trimmed)
                || kind.rawValue.localizedCaseInsensitiveContains(trimmed)
        }
    }
}

/// Pure summary of built-in AI actions whose output mode differs from their built-in default.
enum AIOutputModesSummary {
    static func overriddenKinds(
        actions: [AITransformKind] = AITransformKind.builtInPalette,
        modeProvider: (AITransformKind) -> AIOutputMode = { AIPreferences.outputMode(for: $0) }
    ) -> [AITransformKind] {
        actions.filter { modeProvider($0) != $0.defaultOutputMode }
    }
}

// MARK: - Keyable sheet panel

private final class AIOutputModesKeyablePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Category filter pill

private final class OutputModeFilterPill: NSButton {
    let category: AIOutputModeCategory
    var isSelectedPill: Bool {
        didSet {
            needsDisplay = true
            refreshAccessibilityState()
        }
    }
    private var hovering = false { didSet { needsDisplay = true } }

    init(
        category: AIOutputModeCategory,
        title: String,
        isSelected: Bool,
        target: AnyObject?,
        action: Selector?
    ) {
        self.category = category
        self.isSelectedPill = isSelected
        super.init(frame: .zero)
        self.title = title
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        font = DevTypeTheme.font(11.5, .medium)
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(.radioButton)
        setAccessibilityLabel(title)
        refreshAccessibilityState()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func refreshAccessibilityState() {
        setAccessibilityValue(isSelectedPill ? 1 : 0)
    }

    override var intrinsicContentSize: NSSize {
        let textSize = (title as NSString).size(withAttributes: [
            .font: font ?? DevTypeTheme.font(11.5, .medium)
        ])
        return NSSize(width: ceil(textSize.width) + 22, height: 24)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func draw(_ dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 0.5, dy: 0.5)
        let radius = rect.height / 2
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)

        if isSelectedPill {
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.28 : 0.20).setFill()
            path.fill()
            DevTypeTheme.accent.withAlphaComponent(hovering ? 0.65 : 0.45).setStroke()
        } else {
            DevTypeTheme.contrastOverlay(hovering ? 0.10 : 0.05).setFill()
            path.fill()
            DevTypeTheme.hairline.setStroke()
        }
        path.lineWidth = 1
        path.stroke()

        let textColor: NSColor = isSelectedPill ? DevTypeTheme.textPrimary : DevTypeTheme.textSecondary
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? DevTypeTheme.font(11.5, .medium),
            .foregroundColor: textColor
        ]
        let textSize = (title as NSString).size(withAttributes: attributes)
        let origin = NSPoint(
            x: (bounds.width - textSize.width) / 2,
            y: (bounds.height - textSize.height) / 2
        )
        (title as NSString).draw(at: origin, withAttributes: attributes)
    }
}

// MARK: - Sheet controller

/// Searchable modal sheet for customizing per-action AI output modes across all 24 built-in actions.
final class AIOutputModesSheetController: NSViewController, NSSearchFieldDelegate {

    static let panelSize = NSSize(width: 460, height: 560)

    private let loc: LocalizationManager
    private let actions: [AITransformKind]
    private let onChange: (() -> Void)?
    private let onDismiss: (() -> Void)?

    private weak var hostWindow: NSWindow?
    private weak var presentedPanel: NSPanel?
    private var didDismiss = false

    private(set) var selectedCategory: AIOutputModeCategory = .all
    private(set) var searchQuery: String = ""
    private(set) var filteredActions: [AITransformKind] = []

    let searchField = NSSearchField()
    private var categoryPills: [OutputModeFilterPill] = []
    private let rowsStack = NSStackView()
    private let emptyLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(12.5),
        color: DevTypeTheme.textTertiary
    )
    private var rowPopups: [AITransformKind: NSPopUpButton] = [:]

    init(
        actions: [AITransformKind] = AITransformKind.builtInPalette,
        loc: LocalizationManager = .shared,
        onChange: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.actions = actions
        self.loc = loc
        self.onChange = onChange
        self.onDismiss = onDismiss
        self.filteredActions = actions
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    @discardableResult
    static func present(
        from hostWindow: NSWindow?,
        loc: LocalizationManager = .shared,
        onChange: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> AIOutputModesSheetController {
        let panel = AIOutputModesKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        DevTypeTheme.styleFloatingPanel(panel)

        let controller = AIOutputModesSheetController(
            loc: loc,
            onChange: onChange,
            onDismiss: onDismiss
        )
        controller.hostWindow = hostWindow
        controller.presentedPanel = panel

        panel.contentView = controller.view
        panel.dtLockContentSize(panelSize)

        if let hostWindow {
            hostWindow.beginSheet(panel, completionHandler: nil)
        } else {
            panel.center()
            WindowOrdering.makeKeyAndOrderFront(panel, context: "AIOutputModesSheet")
            NSApp.activate(ignoringOtherApps: true)
        }
        return controller
    }

    override func loadView() {
        let glass = GlassContainerView(
            cornerRadius: DevTypeTheme.Radius.card,
            tint: DevTypeTheme.accent.withAlphaComponent(0.06),
            material: .popover
        )
        glass.frame = NSRect(origin: .zero, size: Self.panelSize)
        let root = glass.contentView

        // Header
        let titleLabel = DevTypeTheme.makeLabel(
            loc.s("prefs.ai.output.sheet.title"),
            font: DevTypeTheme.font(17, .semibold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        searchField.translatesAutoresizingMaskIntoConstraints = false
        searchField.placeholderString = loc.s("prefs.ai.output.sheet.searchPlaceholder", actions.count)
        searchField.font = DevTypeTheme.font(13)
        searchField.focusRingType = .none
        searchField.delegate = self
        searchField.target = self
        searchField.action = #selector(searchFieldAction)
        searchField.setAccessibilityLabel(loc.s("prefs.ai.output.sheet.searchPlaceholder", actions.count))

        categoryPills = AIOutputModeCategory.allCases.map { category in
            OutputModeFilterPill(
                category: category,
                title: category.title(totalCount: actions.count, loc: loc),
                isSelected: category == selectedCategory,
                target: self,
                action: #selector(categoryPillClicked(_:))
            )
        }
        let pillsRow = NSStackView(views: categoryPills)
        pillsRow.orientation = .horizontal
        pillsRow.alignment = .centerY
        pillsRow.spacing = 6
        pillsRow.translatesAutoresizingMaskIntoConstraints = false

        let headerHairline = DevTypeTheme.makeHairline()

        // Scrollable action list
        let scroll = NSScrollView()
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false

        let document = FlippedView()
        document.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = document

        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(rowsStack)

        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.stringValue = loc.s("prefs.ai.output.sheet.empty")
        emptyLabel.alignment = .center
        emptyLabel.isHidden = true

        // Footer
        let footerHairline = DevTypeTheme.makeHairline()

        let restoreButton = CapsuleButton(
            title: loc.s("prefs.ai.output.restoreDefaults"),
            style: .secondary,
            target: self,
            action: #selector(restoreDefaultsClicked)
        )
        let doneButton = CapsuleButton(
            title: loc.s("common.done"),
            style: .primary,
            target: self,
            action: #selector(doneClicked)
        )
        doneButton.keyEquivalent = "\r"

        for subview in [
            titleLabel, searchField, pillsRow, headerHairline,
            scroll, emptyLabel, footerHairline, restoreButton, doneButton
        ] {
            root.addSubview(subview)
        }

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: root.topAnchor, constant: 18),
            titleLabel.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -18),

            searchField.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            searchField.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),

            pillsRow.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 10),
            pillsRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            pillsRow.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -18),

            headerHairline.topAnchor.constraint(equalTo: pillsRow.bottomAnchor, constant: 12),
            headerHairline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            headerHairline.trailingAnchor.constraint(equalTo: root.trailingAnchor),

            scroll.topAnchor.constraint(equalTo: headerHairline.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerHairline.topAnchor),

            rowsStack.topAnchor.constraint(equalTo: document.topAnchor),
            rowsStack.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            rowsStack.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            rowsStack.bottomAnchor.constraint(equalTo: document.bottomAnchor),
            document.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),

            emptyLabel.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: scroll.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: root.leadingAnchor, constant: 24),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -24),

            footerHairline.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            footerHairline.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            footerHairline.bottomAnchor.constraint(equalTo: doneButton.topAnchor, constant: -12),

            restoreButton.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 18),
            restoreButton.centerYAnchor.constraint(equalTo: doneButton.centerYAnchor),

            doneButton.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -18),
            doneButton.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        view = glass
        rebuildRows()
    }

    override func cancelOperation(_ sender: Any?) {
        dismissSheet()
    }

    // MARK: - Filtering & state

    func applySearchQuery(_ query: String) {
        searchQuery = query
        if searchField.stringValue != query {
            searchField.stringValue = query
        }
        rebuildRows()
    }

    func selectCategory(_ category: AIOutputModeCategory) {
        selectedCategory = category
        for pill in categoryPills {
            pill.isSelectedPill = pill.category == category
        }
        rebuildRows()
    }

    func popup(for kind: AITransformKind) -> NSPopUpButton? {
        rowPopups[kind]
    }

    func dismissSheet() {
        guard !didDismiss else { return }
        didDismiss = true
        if let panel = presentedPanel {
            if let host = hostWindow, panel.isSheet {
                host.endSheet(panel)
            }
            panel.close()
        }
        presentedPanel = nil
        hostWindow = nil
        onDismiss?()
    }

    private func rebuildRows() {
        filteredActions = AIOutputModesFilter.filter(
            actions: actions,
            category: selectedCategory,
            query: searchQuery,
            localize: { [loc] key in loc.s(key) }
        )
        guard isViewLoaded else { return }

        for subview in rowsStack.arrangedSubviews {
            rowsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        rowPopups.removeAll()

        emptyLabel.isHidden = !filteredActions.isEmpty

        for (index, kind) in filteredActions.enumerated() {
            let row = makeActionRow(for: kind)
            rowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true

            if index + 1 < filteredActions.count {
                let divider = DevTypeTheme.makeHairline()
                rowsStack.addArrangedSubview(divider)
                divider.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            }
        }
    }

    private func makeActionRow(for kind: AITransformKind) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let title = loc.s(kind.localizationKey)
        let label = DevTypeTheme.makeLabel(
            title,
            font: DevTypeTheme.font(13),
            color: DevTypeTheme.textPrimary
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let popup = NSPopUpButton(frame: .zero, pullsDown: false)
        popup.translatesAutoresizingMaskIntoConstraints = false
        popup.removeAllItems()
        popup.addItem(withTitle: loc.s("prefs.ai.output.direct"))
        popup.lastItem?.representedObject = AIOutputMode.direct.rawValue
        popup.addItem(withTitle: loc.s("prefs.ai.output.preview"))
        popup.lastItem?.representedObject = AIOutputMode.preview.rawValue
        popup.selectItem(at: AIPreferences.outputMode(for: kind) == .direct ? 0 : 1)
        popup.target = self
        popup.action = #selector(rowOutputModeChanged(_:))
        popup.setAccessibilityLabel(title)
        rowPopups[kind] = popup

        row.addSubview(label)
        row.addSubview(popup)
        NSLayoutConstraint.activate([
            row.heightAnchor.constraint(equalToConstant: 42),
            label.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 18),
            label.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: popup.leadingAnchor, constant: -12),
            popup.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -18),
            popup.centerYAnchor.constraint(equalTo: row.centerYAnchor),
            popup.widthAnchor.constraint(greaterThanOrEqualToConstant: 110)
        ])
        return row
    }

    // MARK: - Actions

    func controlTextDidChange(_ obj: Notification) {
        applySearchQuery(searchField.stringValue)
    }

    @objc private func searchFieldAction() {
        applySearchQuery(searchField.stringValue)
    }

    @objc private func categoryPillClicked(_ sender: OutputModeFilterPill) {
        selectCategory(sender.category)
    }

    @objc private func rowOutputModeChanged(_ sender: NSPopUpButton) {
        guard let raw = sender.selectedItem?.representedObject as? String,
              let mode = AIOutputMode(rawValue: raw),
              let kind = rowPopups.first(where: { $0.value === sender })?.key else { return }
        AIPreferences.setOutputMode(mode, for: kind)
        onChange?()
    }

    @objc func restoreDefaultsClicked() {
        for kind in actions {
            AIPreferences.resetOutputMode(for: kind)
        }
        for (kind, popup) in rowPopups {
            popup.selectItem(at: AIPreferences.outputMode(for: kind) == .direct ? 0 : 1)
        }
        onChange?()
    }

    @objc func doneClicked() {
        dismissSheet()
    }
}
