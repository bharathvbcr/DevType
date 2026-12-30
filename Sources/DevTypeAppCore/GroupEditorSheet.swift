import AppKit
import ExpanderEngine

final class GroupEditorKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Values produced by the group editor (create & edit share the same shape).
struct GroupDraft: Equatable {
    var name: String
    var symbol: String
    var colorHex: String
    var enabled: Bool
    /// Whether snippets in this group appear in Inline Search (Quick Search).
    var includeInQuickSearch: Bool = true
    /// §4.4 at group level. Applies to every snippet in the group, composed with each
    /// snippet's own scope — see `SnippetStore.expandableSnippets`.
    var scope: SnippetAppScope = .unscoped
    /// Whether this subgroup inherits parent scope rules or evaluates its own scope independently.
    var scopeInheritanceMode: GroupScopeInheritanceMode = .inheritAndRestrict
    /// Group-level default expansion policy inherited by snippets without an explicit override.
    var expansionPolicy: ExpansionPolicy?
    /// Group-level default case-matching mode inherited by snippets without an explicit override.
    var caseMode: CaseMatchingMode?
    /// Dynamic trigger prefix inherited by snippets in this group and its descendant subgroups.
    var triggerPrefix: String = ""
    /// Dynamic trigger suffix inherited by snippets in this group and its descendant subgroups.
    var triggerSuffix: String = ""
    /// Parent group ID (`nil` means Top Level).
    var parentID: UUID?
}

/// Selectable parent choice shown in `GroupEditorSheet`'s parent-group picker.
struct GroupParentOption: Equatable {
    let id: UUID?
    let title: String
    let inheritedAffixes: (prefix: String, suffix: String)
    let inheritedScopeGroups: [SnippetGroup]
    let ancestorChainDisabled: Bool

    init(
        id: UUID?,
        title: String,
        inheritedAffixes: (prefix: String, suffix: String),
        inheritedScopeGroups: [SnippetGroup] = [],
        ancestorChainDisabled: Bool = false
    ) {
        self.id = id
        self.title = title
        self.inheritedAffixes = inheritedAffixes
        self.inheritedScopeGroups = inheritedScopeGroups
        self.ancestorChainDisabled = ancestorChainDisabled
    }

    static func == (lhs: GroupParentOption, rhs: GroupParentOption) -> Bool {
        lhs.id == rhs.id
            && lhs.title == rhs.title
            && lhs.inheritedAffixes.prefix == rhs.inheritedAffixes.prefix
            && lhs.inheritedAffixes.suffix == rhs.inheritedAffixes.suffix
            && lhs.inheritedScopeGroups == rhs.inheritedScopeGroups
            && lhs.ancestorChainDisabled == rhs.ancestorChainDisabled
    }
}

/// Glass sheet for creating / editing a snippet group: name, SF-symbol icon,
/// color tag, enable toggle, and default expansion policy. Validation errors render inline (crimson label).
enum GroupEditorSheet {
    /// Sized once here so the panel, its glass container and the size lock can never disagree.
    static let panelSize = NSSize(width: 400, height: 636)

    private static let presenter = ModalSheetPresenter(context: "GroupEditor")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        existing: SnippetGroup?,
        inheritedAffixes: (prefix: String, suffix: String) = ("", ""),
        parentOptions: [GroupParentOption] = [],
        initialParentID: UUID? = nil,
        loc: LocalizationManager = .shared,
        validate: @escaping (_ name: String) -> String?,
        validateDraft: ((_ draft: GroupDraft) -> String?)? = nil,
        completion: @escaping (GroupDraft?) -> Void
    ) {
        // Same single-instance contract as MacroPalettePanel.present: a second
        // presentation while one is up would overwrite the statics, and finishing
        // the first would then nil them out from under the second — leaving it
        // unclosable by any path but its own.
        if presenter.isOpen { return }
        let panel = GroupEditorKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        panel.configureTitle(loc.s(existing == nil ? "groupeditor.add" : "groupeditor.edit"))

        let controller = GroupEditorController(
            existing: existing,
            inheritedAffixes: inheritedAffixes,
            parentOptions: parentOptions,
            initialParentID: initialParentID,
            loc: loc,
            validate: validate,
            validateDraft: validateDraft,
            onFinish: { result in
                if let result {
                    presenter.dismiss {
                        completion(result)
                    }
                } else {
                    presenter.requestCancel(loc: loc) {
                        completion(nil)
                    }
                }
            }
        )
        panel.contentView = controller.view
        // Fixed-size sheet: a validation message or a long group name must truncate inside it,
        // never resize it. See `dtLockContentSize`.
        panel.dtLockContentSize(panelSize)
        panel.registerInlineReturnAction(for: controller.symbolField)
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }
        controller.rebuildKeyViewLoop(in: panel)

        presenter.present(window: panel, controller: controller, from: hostWindow) {
            controller.focusNameField()
        }
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Icon choice button

/// One selectable SF-symbol cell in the icon picker grid.
///
/// §4: this is a one-of-many picker whose entire state was carried by a border
/// and a tint — image-only, unlabelled, and invisible to VoiceOver. It is now a
/// `.radioButton` with a spoken symbol name and a selected / not-selected value.
final class IconChoiceButton: NSButton, ThemeReactive, AccessibleRadioChoiceControl {
    let symbolName: String
    private var isChoiceSelected = false
    private var selectedTint: NSColor = DevTypeTheme.accent
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingSelectionMarker: Bool { isChoiceSelected && lastSnapshot.differentiateWithoutColor }

    init(symbolName: String, target: AnyObject?, action: Selector?) {
        self.symbolName = symbolName
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)
        layer?.cornerRadius = 8

        // `DevTypeAccessibility.symbolDescription` already curates / humanizes
        // every SF Symbol name the app renders — reuse it rather than inventing
        // a second table of icon names.
        let spokenName = DevTypeAccessibility.symbolDescription(symbolName)
        toolTip = spokenName
        configureRadioChoiceAccessibility(label: spokenName, isSelected: false)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let side = max(34, lastSnapshot.scaled(14) + 20)
        return NSSize(width: side, height: side)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        rebuildSymbolImage()
        applyAppearance()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isShowingSelectionMarker,
           let badge = DevTypeTheme.tintedSymbol(
               "checkmark.circle.fill",
               size: lastSnapshot.scaled(9),
               weight: .bold,
               color: selectedTint
           ) {
            let badgeRect = NSRect(
                x: bounds.maxX - badge.size.width - 2,
                y: bounds.maxY - badge.size.height - 2,
                width: badge.size.width,
                height: badge.size.height
            )
            badge.draw(
                in: badgeRect,
                from: .zero,
                operation: .sourceOver,
                fraction: 1.0,
                respectFlipped: true,
                hints: nil
            )
        }
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 8, policy: focusRing)
    }

    func setSelected(_ selected: Bool, tint: NSColor) {
        isChoiceSelected = selected
        selectedTint = tint
        rebuildSymbolImage()
        applyAppearance()
        needsDisplay = true
        // §5.2: selection is conveyed by border + tint alone on screen; the AX
        // value reports native numeric radio state (0 / 1).
        updateRadioChoiceAccessibilitySelection(selected)
    }

    private func rebuildSymbolImage() {
        let iconSize = lastSnapshot.scaled(14)
        if isChoiceSelected {
            image = DevTypeTheme.tintedSymbol(symbolName, size: iconSize, weight: .semibold, color: selectedTint)
        } else {
            image = DevTypeTheme.tintedSymbol(symbolName, size: iconSize, weight: .medium, color: DevTypeTheme.textSecondary)
        }
    }

    private func applyAppearance() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            if isChoiceSelected {
                layer?.backgroundColor = selectedTint.withAlphaComponent(0.22).cgColor
                layer?.borderWidth = lastSnapshot.strongBorderWidth
                layer?.borderColor = (
                    lastSnapshot.increaseContrast ? selectedTint : selectedTint.withAlphaComponent(0.65)
                ).cgColor
            } else {
                layer?.backgroundColor = DevTypeTheme.subtleControlFill.cgColor
                layer?.borderWidth = lastSnapshot.increaseContrast ? lastSnapshot.borderWidth : 0
                layer?.borderColor = lastSnapshot.increaseContrast ? DevTypeTheme.textSecondary.cgColor : nil
            }
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

}

// MARK: - Color swatch button

/// Round color swatch; empty hex = "no color" (accent default).
///
/// §4 / §5.2: a swatch whose only content is a fill colour is the textbook case
/// of "state conveyed by colour alone". Each one now carries a spoken colour
/// name and a selected / not-selected value.
final class ColorSwatchButton: NSButton, ThemeReactive, AccessibleRadioChoiceControl {
    let colorHex: String
    private var isSwatchSelected = false
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingSelectionMarker: Bool { isSwatchSelected && lastSnapshot.differentiateWithoutColor }

    /// Localization keys for the palette in `DevTypeTheme.groupColorPalette`
    /// order. Keyed by hex so a palette reorder cannot silently mislabel them.
    private static let colorNameKeys: [String: String] = [
        "#DC2626": "ax.color.red",
        "#F97316": "ax.color.orange",
        "#FACC15": "ax.color.yellow",
        "#30D159": "ax.color.green",
        "#0A84FF": "ax.color.blue",
        "#BF5AF2": "ax.color.purple",
        "#FF375F": "ax.color.pink",
        "#8E8E93": "ax.color.gray"
    ]

    static func spokenName(forHex hex: String) -> String {
        let loc = LocalizationManager.shared
        if let key = colorNameKeys[hex.uppercased()] { return loc.s(key) }
        // Unknown / empty hex is the "no colour" swatch.
        return hex.isEmpty ? loc.s("ax.color.none") : hex
    }

    init(colorHex: String, target: AnyObject?, action: Selector?) {
        self.colorHex = colorHex
        super.init(frame: .zero)
        self.target = target
        self.action = action
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .vertical)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .vertical)

        let name = Self.spokenName(forHex: colorHex)
        toolTip = name
        configureRadioChoiceAccessibility(label: name, isSelected: false)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var intrinsicContentSize: NSSize {
        let side = max(20, lastSnapshot.scaled(14) + 6)
        return NSSize(width: side, height: side)
    }

    override func layout() {
        super.layout()
        let side = bounds.height > 0 ? bounds.height : intrinsicContentSize.height
        layer?.cornerRadius = side / 2
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        applyAppearance()
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
        needsDisplay = true
    }

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted {
            focusRing.didBecomeFirstResponder(in: self)
        }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned {
            focusRing.didResignFirstResponder(in: self)
        }
        return resigned
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        if isShowingSelectionMarker {
            let inkColor: NSColor
            if let swatchColor = DevTypeTheme.colorFromHex(colorHex),
               let rgb = swatchColor.usingColorSpace(.sRGB) {
                let luminance = 0.2_126 * rgb.redComponent + 0.7_152 * rgb.greenComponent + 0.0_722 * rgb.blueComponent
                inkColor = luminance > 0.55 ? .black : .white
            } else {
                inkColor = DevTypeTheme.textPrimary
            }
            if let check = DevTypeTheme.tintedSymbol(
                "checkmark",
                size: lastSnapshot.scaled(10),
                weight: .bold,
                color: inkColor
            ) {
                let checkRect = NSRect(
                    x: (bounds.width - check.size.width) / 2,
                    y: (bounds.height - check.size.height) / 2,
                    width: check.size.width,
                    height: check.size.height
                )
                check.draw(
                    in: checkRect,
                    from: .zero,
                    operation: .sourceOver,
                    fraction: 1.0,
                    respectFlipped: true,
                    hints: nil
                )
            }
        }
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: nil, policy: focusRing)
    }

    func setSelected(_ selected: Bool) {
        isSwatchSelected = selected
        applyAppearance()
        needsDisplay = true
        updateRadioChoiceAccessibilitySelection(selected)
    }

    private func applyAppearance() {
        let side = bounds.height > 0 ? bounds.height : intrinsicContentSize.height
        layer?.cornerRadius = side / 2
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            let swatchColor = DevTypeTheme.colorFromHex(colorHex)
            layer?.backgroundColor = (swatchColor ?? NSColor.clear).cgColor
            if isSwatchSelected {
                layer?.borderWidth = lastSnapshot.increaseContrast ? max(2.5, lastSnapshot.strongBorderWidth) : 2
                layer?.borderColor = DevTypeTheme.swatchSelectionRing.cgColor
            } else if swatchColor != nil {
                layer?.borderWidth = lastSnapshot.increaseContrast ? lastSnapshot.borderWidth : 0
                layer?.borderColor = lastSnapshot.increaseContrast ? DevTypeTheme.swatchSelectionRing.cgColor : nil
            } else {
                // "No color" swatch: hollow circle with a subtle outline.
                layer?.borderWidth = lastSnapshot.increaseContrast ? max(2.0, lastSnapshot.strongBorderWidth) : 1.5
                layer?.borderColor = (
                    lastSnapshot.increaseContrast ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
                ).cgColor
            }
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }
}

// MARK: - Controller

final class GroupEditorController: NSViewController, NSTextFieldDelegate, ModalSheetDirtyStateChecking {
    private static let iconChoices: [String] = [
        "folder.fill", "tag.fill", "star.fill", "bolt.fill", "envelope.fill",
        "terminal.fill", "curlybraces", "doc.text.fill", "link", "person.fill",
        "briefcase.fill", "bookmark.fill", "heart.fill", "wrench.and.screwdriver.fill"
    ]

    private let existing: SnippetGroup?
    private let inheritedAffixes: (prefix: String, suffix: String)
    private let parentOptions: [GroupParentOption]
    private var selectedParentID: UUID?
    private let loc: LocalizationManager
    private let validate: (String) -> String?
    private let validateDraft: ((GroupDraft) -> String?)?
    private let onFinish: (GroupDraft?) -> Void
    let announcementCoordinator: VoiceOverAnnouncementCoordinator

    private let nameField = GlassTextField()
    private let parentPopup = DevTypeTheme.makePopUpButton(style: .body, weight: .regular)
    private let prefixField = GlassTextField()
    private let suffixField = GlassTextField()
    private let inheritedAffixesLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private let enabledSwitch = NSSwitch()
    private let quickSearchSwitch = NSSwitch()
    private let errorLabel = DevTypeTheme.makeLabel("", style: .caption2, weight: .medium, color: DevTypeTheme.accentBright, wrapping: true)
    private lazy var validationFeedback = InlineValidationFeedback(
        label: errorLabel,
        coordinator: announcementCoordinator
    )

    private var selectedSymbol: String
    private var selectedColorHex: String
    private var headerBadge: IconBadgeView?
    let symbolField = ThemedTextField(style: .caption2, minimumHeight: 20)
    private let colorWell = NSColorWell()
    private var groupScope: SnippetAppScope = .unscoped
    private var selectedScopeInheritanceMode: GroupScopeInheritanceMode
    private weak var scopeButton: NSButton?
    private let scopeInheritanceControl = DevTypeTheme.makeSegmentedControl()
    private let effectiveScopePreviewLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .medium,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    private var scopeInheritanceStack: NSStackView?
    private let expansionModeControl = DevTypeTheme.makeSegmentedControl()
    private let delimiterSetControl = DevTypeTheme.makeSegmentedControl()
    private let customDelimitersField = GlassTextField()
    private let delimiterHelpLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro, weight: .regular,
        color: DevTypeTheme.textTertiary,
        wrapping: true
    )
    private let caseModeControl = DevTypeTheme.makeSegmentedControl()
    private var iconButtons: [IconChoiceButton] = []
    private var swatchButtons: [ColorSwatchButton] = []
    private var cancelButton: CapsuleButton?
    private var saveButton: CapsuleButton?
    private let keyViewLoopCoordinator = KeyViewLoopCoordinator()
    /// The policy the controls were seeded with. A group with no stored policy is shown
    /// `.default`, but that must not be written back unless the user changes the controls.
    private var shownExpansionPolicy: ExpansionPolicy = .default
    /// The case mode the control was seeded with. A group with no stored `caseMode` is shown
    /// `.caseSensitive`, but that must not be written back unless the user changes the control.
    private var shownCaseMode: CaseMatchingMode = .caseSensitive
    private var initialDraft: GroupDraft?

    init(
        existing: SnippetGroup?,
        inheritedAffixes: (prefix: String, suffix: String) = ("", ""),
        parentOptions: [GroupParentOption] = [],
        initialParentID: UUID? = nil,
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        validate: @escaping (String) -> String?,
        validateDraft: ((GroupDraft) -> String?)? = nil,
        onFinish: @escaping (GroupDraft?) -> Void
    ) {
        self.existing = existing
        self.inheritedAffixes = inheritedAffixes
        self.parentOptions = parentOptions
        self.selectedParentID = initialParentID ?? existing?.parentID
        self.loc = loc
        self.announcementCoordinator = announcementCoordinator
        self.validate = validate
        self.validateDraft = validateDraft
        self.onFinish = onFinish
        let trimmedSymbol = existing?.symbol.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.selectedSymbol = trimmedSymbol.isEmpty ? Self.iconChoices[0] : trimmedSymbol
        self.selectedColorHex = existing?.colorHex ?? ""
        self.selectedScopeInheritanceMode = existing?.scopeInheritanceMode ?? .inheritAndRestrict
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
        glass.frame = NSRect(origin: .zero, size: GroupEditorSheet.panelSize)
        let root = glass.contentView
        let sheetScroll = ThemedSheetScrollContainer()
        root.addSubview(sheetScroll)
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        // Header
        let isNew = existing == nil
        let badge = IconBadgeView(
            symbol: selectedSymbol,
            tint: DevTypeTheme.tint(forGroupColorHex: selectedColorHex),
            size: 34,
            pointSize: 15
        )
        headerBadge = badge
        let headerLabel = DevTypeTheme.makeLabel(
            loc.s(isNew ? "groupeditor.add" : "groupeditor.edit"),
            style: .headline, weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(badge)
        body.addSubview(headerLabel)

        // Name & Parent Group
        let nameCaption = caption(loc.s("groupeditor.name"))
        nameField.setThemedPlaceholder(SnippetDocument.defaultGroupName, style: .body)
        nameField.stringValue = existing?.name ?? ""
        // §4: the caption is a separate label, so VoiceOver cannot infer it.
        nameField.setAccessibilityLabel(loc.s("ax.groupeditor.name"))
        nameField.identifier = NSUserInterfaceItemIdentifier("groupeditor.nameField")

        let nameSectionStack = NSStackView(views: [nameCaption, nameField])
        nameSectionStack.orientation = .vertical
        nameSectionStack.alignment = .leading
        nameSectionStack.spacing = 4
        nameSectionStack.translatesAutoresizingMaskIntoConstraints = false

        let parentCaption = caption(loc.s("groupeditor.parent"))
        parentPopup.translatesAutoresizingMaskIntoConstraints = false
        parentPopup.controlSize = .regular
        parentPopup.identifier = NSUserInterfaceItemIdentifier("groupeditor.parentPopup")
        parentPopup.setAccessibilityLabel(loc.s("ax.groupeditor.parent"))
        parentPopup.target = self
        parentPopup.action = #selector(parentChanged(_:))
        parentPopup.removeAllItems()
        for option in parentOptions {
            parentPopup.addItem(withTitle: option.title)
        }
        if let selectedIndex = parentOptions.firstIndex(where: { $0.id == selectedParentID }) {
            parentPopup.selectItem(at: selectedIndex)
        } else if !parentOptions.isEmpty {
            parentPopup.selectItem(at: 0)
            selectedParentID = parentOptions[0].id
        }

        let parentSectionStack = NSStackView(views: [parentCaption, parentPopup])
        parentSectionStack.orientation = .vertical
        parentSectionStack.alignment = .leading
        parentSectionStack.spacing = 4
        parentSectionStack.translatesAutoresizingMaskIntoConstraints = false
        parentSectionStack.isHidden = parentOptions.isEmpty

        let identityStack = NSStackView(views: [nameSectionStack, parentSectionStack])
        identityStack.orientation = .vertical
        identityStack.alignment = .leading
        identityStack.spacing = 12
        identityStack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(identityStack)

        // Icon grid (two rows of seven)
        let iconCaption = caption(loc.s("groupeditor.icon"))
        body.addSubview(iconCaption)
        iconButtons = Self.iconChoices.map { symbol in
            IconChoiceButton(symbolName: symbol, target: self, action: #selector(iconTapped(_:)))
        }
        let iconRowOne = NSStackView(views: Array(iconButtons.prefix(7)))
        let iconRowTwo = NSStackView(views: Array(iconButtons.suffix(from: 7)))
        for row in [iconRowOne, iconRowTwo] {
            row.orientation = .horizontal
            row.spacing = 8
        }
        let iconGrid = NSStackView(views: [iconRowOne, iconRowTwo])
        iconGrid.orientation = .vertical
        iconGrid.alignment = .leading
        iconGrid.spacing = 8
        iconGrid.translatesAutoresizingMaskIntoConstraints = false
        // §4: name the radio group so its 14 members have a spoken container.
        iconGrid.setAccessibilityRole(NSAccessibility.Role.radioGroup)
        iconGrid.setAccessibilityLabel(loc.s("ax.groupeditor.icon"))
        body.addSubview(iconGrid)

        // Any SF Symbol, not just the fourteen above. `SnippetGroup.symbol` has always been a
        // free-form string — the grid was the only thing narrowing it — so this needs no model
        // change and an unrecognised name is refused rather than stored as a blank icon.
        symbolField.placeholderString = loc.s("groupeditor.symbol.placeholder")
        symbolField.target = self
        symbolField.action = #selector(customSymbolEntered)
        symbolField.setAccessibilityLabel(loc.s("groupeditor.symbol.placeholder"))
        symbolField.toolTip = loc.s("groupeditor.symbol.help")
        if !Self.iconChoices.contains(selectedSymbol) {
            symbolField.stringValue = selectedSymbol
        }
        body.addSubview(symbolField)

        // Color swatches ("none" + palette)
        let colorCaption = caption(loc.s("groupeditor.color"))
        body.addSubview(colorCaption)
        swatchButtons = ([""] + DevTypeTheme.groupColorPalette).map { hex in
            ColorSwatchButton(colorHex: hex, target: self, action: #selector(colorTapped(_:)))
        }
        // Same story for the colour: `colorHex` stores any "#RRGGBB", the palette was the only
        // thing limiting it to eight.
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.target = self
        colorWell.action = #selector(customColorPicked)
        colorWell.setAccessibilityLabel(loc.s("groupeditor.color.custom"))
        colorWell.toolTip = loc.s("groupeditor.color.custom")
        colorWell.widthAnchor.constraint(equalToConstant: 28).isActive = true
        colorWell.heightAnchor.constraint(equalToConstant: 20).isActive = true
        if let current = DevTypeTheme.colorFromHex(existing?.colorHex ?? "") {
            colorWell.color = current
        }

        let swatchRow = NSStackView(views: swatchButtons + [colorWell])
        swatchRow.orientation = .horizontal
        swatchRow.spacing = 10
        swatchRow.translatesAutoresizingMaskIntoConstraints = false
        swatchRow.setAccessibilityRole(NSAccessibility.Role.radioGroup)
        swatchRow.setAccessibilityLabel(loc.s("ax.groupeditor.color"))
        body.addSubview(swatchRow)

        // Enabled toggle
        enabledSwitch.state = (existing?.enabled ?? true) ? .on : .off
        enabledSwitch.controlSize = .small
        enabledSwitch.translatesAutoresizingMaskIntoConstraints = false
        // §4: NSSwitch has no title of its own; the adjacent label is a separate view.
        enabledSwitch.setAccessibilityLabel(loc.s("ax.groupeditor.enabled"))
        let enabledLabel = DevTypeTheme.makeLabel(
            loc.s("groupeditor.enabled"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        enabledLabel.translatesAutoresizingMaskIntoConstraints = false
        groupScope = SnippetAppScope(
            includeApps: existing?.includeApps ?? [],
            excludeApps: existing?.excludeApps ?? [],
            includeWindowTitles: existing?.includeWindowTitles ?? [],
            excludeWindowTitles: existing?.excludeWindowTitles ?? [],
            includeURLs: existing?.includeURLs ?? [],
            excludeURLs: existing?.excludeURLs ?? []
        )
        let scopeTitle = SnippetAppScopeSummary.chipTitle(scope: groupScope, loc: loc)
        let scope = DevTypeTheme.makeButton(
            title: scopeTitle,
            target: self,
            action: #selector(editScope),
            style: .caption2
        )
        scope.bezelStyle = .rounded
        scope.controlSize = .small
        scope.translatesAutoresizingMaskIntoConstraints = false
        scope.toolTip = loc.s("groupeditor.scope.help")
        scope.setAccessibilityLabel(loc.s("groupeditor.scope.label"))
        scope.setAccessibilityValue(scopeTitle)
        scope.setAccessibilityHelp(loc.s("groupeditor.scope.help"))
        scopeButton = scope

        let spacer = NSView()
        spacer.translatesAutoresizingMaskIntoConstraints = false
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let toggleRow = NSStackView(views: [enabledSwitch, enabledLabel, spacer, scope])
        toggleRow.orientation = .horizontal
        toggleRow.alignment = .centerY
        toggleRow.spacing = 7
        toggleRow.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(toggleRow)

        // Scope inheritance mode & live effective-scope preview (subgroups only)
        let scopeInheritanceCaption = caption(loc.s("groupeditor.scopeInheritance"))
        scopeInheritanceControl.segmentCount = 2
        scopeInheritanceControl.trackingMode = .selectOne
        scopeInheritanceControl.segmentDistribution = .fillEqually
        scopeInheritanceControl.controlSize = .small
        scopeInheritanceControl.setLabel(loc.s("groupeditor.scopeInheritance.inherit"), forSegment: 0)
        scopeInheritanceControl.setLabel(loc.s("groupeditor.scopeInheritance.override"), forSegment: 1)
        scopeInheritanceControl.selectedSegment = selectedScopeInheritanceMode == .overrideParentScope ? 1 : 0
        scopeInheritanceControl.target = self
        scopeInheritanceControl.action = #selector(scopeInheritanceModeChanged)
        scopeInheritanceControl.translatesAutoresizingMaskIntoConstraints = false
        scopeInheritanceControl.identifier = NSUserInterfaceItemIdentifier("groupeditor.scopeInheritanceControl")
        scopeInheritanceControl.setAccessibilityLabel(loc.s("ax.groupeditor.scopeInheritance"))

        effectiveScopePreviewLabel.translatesAutoresizingMaskIntoConstraints = false
        effectiveScopePreviewLabel.maximumNumberOfLines = 3
        effectiveScopePreviewLabel.lineBreakMode = .byWordWrapping
        effectiveScopePreviewLabel.preferredMaxLayoutWidth = GroupEditorSheet.panelSize.width - 40
        effectiveScopePreviewLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        effectiveScopePreviewLabel.identifier = NSUserInterfaceItemIdentifier("groupeditor.effectiveScopePreviewLabel")

        let scopeInheritanceStack = NSStackView(views: [
            scopeInheritanceCaption,
            scopeInheritanceControl,
            effectiveScopePreviewLabel
        ])
        scopeInheritanceStack.orientation = .vertical
        scopeInheritanceStack.alignment = .leading
        scopeInheritanceStack.spacing = 5
        scopeInheritanceStack.translatesAutoresizingMaskIntoConstraints = false
        scopeInheritanceStack.identifier = NSUserInterfaceItemIdentifier("groupeditor.scopeInheritanceSection")
        self.scopeInheritanceStack = scopeInheritanceStack

        // Include in Inline Search toggle
        quickSearchSwitch.state = (existing?.includeInQuickSearch ?? true) ? .on : .off
        quickSearchSwitch.controlSize = .small
        quickSearchSwitch.translatesAutoresizingMaskIntoConstraints = false
        quickSearchSwitch.setAccessibilityLabel(loc.s("ax.groupeditor.includeInQuickSearch"))
        let quickSearchLabel = DevTypeTheme.makeLabel(
            loc.s("groupeditor.includeInQuickSearch"),
            style: .caption, weight: .medium,
            color: DevTypeTheme.textPrimary
        )
        quickSearchLabel.translatesAutoresizingMaskIntoConstraints = false

        let quickSearchRow = NSStackView(views: [quickSearchSwitch, quickSearchLabel])
        quickSearchRow.orientation = .horizontal
        quickSearchRow.alignment = .centerY
        quickSearchRow.spacing = 7
        quickSearchRow.translatesAutoresizingMaskIntoConstraints = false

        let scopeAndQuickSearchStack = NSStackView(views: [scopeInheritanceStack, quickSearchRow])
        scopeAndQuickSearchStack.orientation = .vertical
        scopeAndQuickSearchStack.alignment = .leading
        scopeAndQuickSearchStack.spacing = 10
        scopeAndQuickSearchStack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(scopeAndQuickSearchStack)
        refreshEffectiveScopePreview()

        // Expansion policy section
        let policyHairline = DevTypeTheme.makeHairline()
        body.addSubview(policyHairline)

        let modeCaption = caption(loc.s("groupeditor.expansionMode"))
        body.addSubview(modeCaption)

        expansionModeControl.segmentCount = 3
        expansionModeControl.trackingMode = .selectOne
        expansionModeControl.segmentDistribution = .fillEqually
        expansionModeControl.controlSize = .small
        expansionModeControl.setLabel(loc.s("groupeditor.expansionMode.immediate"), forSegment: 0)
        expansionModeControl.setLabel(loc.s("groupeditor.expansionMode.keepDelimiter"), forSegment: 1)
        expansionModeControl.setLabel(loc.s("groupeditor.expansionMode.abandonDelimiter"), forSegment: 2)
        expansionModeControl.target = self
        expansionModeControl.action = #selector(expansionPolicyChanged)
        expansionModeControl.translatesAutoresizingMaskIntoConstraints = false
        expansionModeControl.setAccessibilityLabel(loc.s("ax.groupeditor.expansionMode"))
        body.addSubview(expansionModeControl)

        let delimiterCaption = caption(loc.s("groupeditor.delimiterSet"))
        body.addSubview(delimiterCaption)

        delimiterSetControl.segmentCount = 3
        delimiterSetControl.trackingMode = .selectOne
        delimiterSetControl.segmentDistribution = .fillEqually
        delimiterSetControl.controlSize = .small
        delimiterSetControl.setLabel(loc.s("groupeditor.delimiterSet.allNonWord"), forSegment: 0)
        delimiterSetControl.setLabel(loc.s("groupeditor.delimiterSet.whitespaceOnly"), forSegment: 1)
        delimiterSetControl.setLabel(loc.s("groupeditor.delimiterSet.custom"), forSegment: 2)
        delimiterSetControl.target = self
        delimiterSetControl.action = #selector(expansionPolicyChanged)
        delimiterSetControl.translatesAutoresizingMaskIntoConstraints = false
        delimiterSetControl.setAccessibilityLabel(loc.s("ax.groupeditor.delimiterSet"))
        body.addSubview(delimiterSetControl)

        customDelimitersField.setTextStyle(.footnote, weight: .medium, family: .monospaced)
        customDelimitersField.setThemedPlaceholder(
            loc.s("groupeditor.delimiterSet.custom.placeholder"),
            style: .caption,
            weight: .regular
        )
        customDelimitersField.setAccessibilityLabel(loc.s("ax.groupeditor.customDelimiters"))

        delimiterHelpLabel.translatesAutoresizingMaskIntoConstraints = false
        delimiterHelpLabel.maximumNumberOfLines = 2
        delimiterHelpLabel.lineBreakMode = .byWordWrapping
        delimiterHelpLabel.preferredMaxLayoutWidth = GroupEditorSheet.panelSize.width - 40

        let delimiterDetailsStack = NSStackView(views: [customDelimitersField, delimiterHelpLabel])
        delimiterDetailsStack.orientation = .vertical
        delimiterDetailsStack.alignment = .leading
        delimiterDetailsStack.spacing = 5
        delimiterDetailsStack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(delimiterDetailsStack)

        let initialPolicy = existing?.effectiveExpansionPolicy ?? .default
        shownExpansionPolicy = initialPolicy
        switch initialPolicy.delimiterMode {
        case .immediate: expansionModeControl.selectedSegment = 0
        case .keepDelimiter: expansionModeControl.selectedSegment = 1
        case .abandonDelimiter: expansionModeControl.selectedSegment = 2
        }
        switch initialPolicy.delimiterSet {
        case .allNonWord:
            delimiterSetControl.selectedSegment = 0
        case .whitespaceOnly:
            delimiterSetControl.selectedSegment = 1
        case .custom(let chars):
            delimiterSetControl.selectedSegment = 2
            customDelimitersField.stringValue = chars
        }
        refreshExpansionPolicyControls()

        let caseModeCaption = caption(loc.s("groupeditor.caseMode"))
        body.addSubview(caseModeCaption)

        caseModeControl.segmentCount = 3
        caseModeControl.trackingMode = .selectOne
        caseModeControl.segmentDistribution = .fillEqually
        caseModeControl.controlSize = .small
        caseModeControl.setLabel(loc.s("groupeditor.caseMode.caseSensitive"), forSegment: 0)
        caseModeControl.setLabel(loc.s("groupeditor.caseMode.ignoreCase"), forSegment: 1)
        caseModeControl.setLabel(loc.s("groupeditor.caseMode.adaptToCase"), forSegment: 2)
        caseModeControl.translatesAutoresizingMaskIntoConstraints = false
        caseModeControl.setAccessibilityLabel(loc.s("ax.groupeditor.caseMode"))
        body.addSubview(caseModeControl)

        let initialCaseMode = existing?.caseMode ?? .caseSensitive
        shownCaseMode = initialCaseMode
        switch initialCaseMode {
        case .caseSensitive: caseModeControl.selectedSegment = 0
        case .ignoreCase: caseModeControl.selectedSegment = 1
        case .adaptToCase: caseModeControl.selectedSegment = 2
        }

        // Trigger affixes section
        let affixesHairline = DevTypeTheme.makeHairline()
        body.addSubview(affixesHairline)

        let prefixCaption = caption(loc.s("groupeditor.triggerPrefix"))
        prefixField.setTextStyle(.footnote, weight: .medium, family: .monospaced)
        prefixField.setThemedPlaceholder(
            loc.s("groupeditor.triggerPrefix.placeholder"),
            style: .caption,
            weight: .regular
        )
        prefixField.stringValue = existing?.triggerPrefix ?? ""
        prefixField.delegate = self
        prefixField.setAccessibilityLabel(loc.s("ax.groupeditor.triggerPrefix"))
        prefixField.identifier = NSUserInterfaceItemIdentifier("groupeditor.triggerPrefixField")

        let suffixCaption = caption(loc.s("groupeditor.triggerSuffix"))
        suffixField.setTextStyle(.footnote, weight: .medium, family: .monospaced)
        suffixField.setThemedPlaceholder(
            loc.s("groupeditor.triggerSuffix.placeholder"),
            style: .caption,
            weight: .regular
        )
        suffixField.stringValue = existing?.triggerSuffix ?? ""
        suffixField.delegate = self
        suffixField.setAccessibilityLabel(loc.s("ax.groupeditor.triggerSuffix"))
        suffixField.identifier = NSUserInterfaceItemIdentifier("groupeditor.triggerSuffixField")

        let prefixColumn = NSStackView(views: [prefixCaption, prefixField])
        prefixColumn.orientation = .vertical
        prefixColumn.alignment = .leading
        prefixColumn.spacing = 4
        prefixColumn.translatesAutoresizingMaskIntoConstraints = false

        let suffixColumn = NSStackView(views: [suffixCaption, suffixField])
        suffixColumn.orientation = .vertical
        suffixColumn.alignment = .leading
        suffixColumn.spacing = 4
        suffixColumn.translatesAutoresizingMaskIntoConstraints = false

        let affixFieldsRow = NSStackView(views: [prefixColumn, suffixColumn])
        affixFieldsRow.orientation = .horizontal
        affixFieldsRow.distribution = .fillEqually
        affixFieldsRow.spacing = 10
        affixFieldsRow.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(affixFieldsRow)

        inheritedAffixesLabel.translatesAutoresizingMaskIntoConstraints = false
        inheritedAffixesLabel.maximumNumberOfLines = 2
        inheritedAffixesLabel.lineBreakMode = .byWordWrapping
        inheritedAffixesLabel.preferredMaxLayoutWidth = GroupEditorSheet.panelSize.width - 40
        inheritedAffixesLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        inheritedAffixesLabel.identifier = NSUserInterfaceItemIdentifier("groupeditor.inheritedAffixesLabel")
        body.addSubview(inheritedAffixesLabel)
        refreshAffixPreview()

        // Inline error
        errorLabel.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.isHidden = true
        errorLabel.maximumNumberOfLines = 2
        errorLabel.lineBreakMode = .byWordWrapping
        // A wrapping label measures itself single-line until told its width; the slot is the
        // name field's width. Without this a long conflict message widened the panel.
        errorLabel.preferredMaxLayoutWidth = GroupEditorSheet.panelSize.width - 40
        errorLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        body.addSubview(errorLabel)

        // Buttons
        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

        let cancelButton = CapsuleButton(
            title: loc.s("common.cancel"),
            style: .secondary,
            target: self,
            action: #selector(cancelTapped)
        )
        cancelButton.keyEquivalent = "\u{1b}"
        let saveButton = CapsuleButton(
            title: loc.s("groupeditor.save"),
            symbol: "checkmark",
            style: .primary,
            target: self,
            action: #selector(saveTapped)
        )
        saveButton.keyEquivalent = "\r"
        self.cancelButton = cancelButton
        self.saveButton = saveButton
        footer.addSubview(cancelButton)
        footer.addSubview(saveButton)

        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),

            badge.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            badge.topAnchor.constraint(equalTo: body.topAnchor, constant: 18),
            headerLabel.leadingAnchor.constraint(equalTo: badge.trailingAnchor, constant: 10),
            headerLabel.centerYAnchor.constraint(equalTo: badge.centerYAnchor),

            identityStack.topAnchor.constraint(equalTo: badge.bottomAnchor, constant: 14),
            identityStack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            identityStack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            nameSectionStack.widthAnchor.constraint(equalTo: identityStack.widthAnchor),
            nameField.widthAnchor.constraint(equalTo: nameSectionStack.widthAnchor),
            parentSectionStack.widthAnchor.constraint(equalTo: identityStack.widthAnchor),
            parentPopup.widthAnchor.constraint(equalTo: parentSectionStack.widthAnchor),

            iconCaption.topAnchor.constraint(equalTo: identityStack.bottomAnchor, constant: 12),
            iconCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            iconGrid.topAnchor.constraint(equalTo: iconCaption.bottomAnchor, constant: 6),
            iconGrid.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),

            symbolField.topAnchor.constraint(equalTo: iconGrid.bottomAnchor, constant: 8),
            symbolField.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            symbolField.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            colorCaption.topAnchor.constraint(equalTo: symbolField.bottomAnchor, constant: 12),
            colorCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            swatchRow.topAnchor.constraint(equalTo: colorCaption.bottomAnchor, constant: 8),
            swatchRow.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),

            toggleRow.topAnchor.constraint(equalTo: swatchRow.bottomAnchor, constant: 14),
            toggleRow.leadingAnchor.constraint(equalTo: nameField.leadingAnchor, constant: 2),
            toggleRow.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            scopeAndQuickSearchStack.topAnchor.constraint(equalTo: toggleRow.bottomAnchor, constant: 10),
            scopeAndQuickSearchStack.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            scopeAndQuickSearchStack.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),
            scopeInheritanceStack.widthAnchor.constraint(equalTo: scopeAndQuickSearchStack.widthAnchor),
            scopeInheritanceControl.widthAnchor.constraint(equalTo: scopeInheritanceStack.widthAnchor),

            policyHairline.topAnchor.constraint(equalTo: scopeAndQuickSearchStack.bottomAnchor, constant: 12),
            policyHairline.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            policyHairline.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            modeCaption.topAnchor.constraint(equalTo: policyHairline.bottomAnchor, constant: 10),
            modeCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            expansionModeControl.topAnchor.constraint(equalTo: modeCaption.bottomAnchor, constant: 5),
            expansionModeControl.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            expansionModeControl.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            delimiterCaption.topAnchor.constraint(equalTo: expansionModeControl.bottomAnchor, constant: 10),
            delimiterCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            delimiterSetControl.topAnchor.constraint(equalTo: delimiterCaption.bottomAnchor, constant: 5),
            delimiterSetControl.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            delimiterSetControl.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            delimiterDetailsStack.topAnchor.constraint(equalTo: delimiterSetControl.bottomAnchor, constant: 6),
            delimiterDetailsStack.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            delimiterDetailsStack.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),
            customDelimitersField.widthAnchor.constraint(equalTo: delimiterDetailsStack.widthAnchor),

            caseModeCaption.topAnchor.constraint(equalTo: delimiterDetailsStack.bottomAnchor, constant: 10),
            caseModeCaption.leadingAnchor.constraint(equalTo: nameCaption.leadingAnchor),
            caseModeControl.topAnchor.constraint(equalTo: caseModeCaption.bottomAnchor, constant: 5),
            caseModeControl.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            caseModeControl.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            affixesHairline.topAnchor.constraint(equalTo: caseModeControl.bottomAnchor, constant: 12),
            affixesHairline.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            affixesHairline.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            affixFieldsRow.topAnchor.constraint(equalTo: affixesHairline.bottomAnchor, constant: 10),
            affixFieldsRow.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            affixFieldsRow.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),
            prefixField.widthAnchor.constraint(equalTo: prefixColumn.widthAnchor),
            suffixField.widthAnchor.constraint(equalTo: suffixColumn.widthAnchor),

            inheritedAffixesLabel.topAnchor.constraint(equalTo: affixFieldsRow.bottomAnchor, constant: 6),
            inheritedAffixesLabel.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            inheritedAffixesLabel.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),

            errorLabel.topAnchor.constraint(equalTo: inheritedAffixesLabel.bottomAnchor, constant: 8),
            errorLabel.leadingAnchor.constraint(equalTo: nameField.leadingAnchor),
            errorLabel.trailingAnchor.constraint(equalTo: nameField.trailingAnchor),
            errorLabel.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -12),

            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            cancelButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            cancelButton.trailingAnchor.constraint(equalTo: saveButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            saveButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            saveButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            saveButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ])

        refreshPickers()
        view = glass
        rebuildKeyViewLoop()
        initialDraft = currentDraft
    }

    @discardableResult
    func rebuildKeyViewLoop(in window: NSWindow? = nil) -> [NSView] {
        guard let cancelButton, let saveButton else { return [] }
        let iconSection: [NSView] = iconButtons + [symbolField]
        let colorSection: [NSView] = swatchButtons + [colorWell]
        let toggleSection: [NSView] = [enabledSwitch, scopeButton, scopeInheritanceControl, quickSearchSwitch].compactMap { $0 }
        let policySection: [NSView] = [expansionModeControl, delimiterSetControl, customDelimitersField, caseModeControl]
        let affixSection: [NSView] = [prefixField, suffixField]
        let footerSection: [NSView] = [cancelButton, saveButton]
        let targetWindow = window ?? (isViewLoaded ? view.window : nil)
        return keyViewLoopCoordinator.update(
            sections: [
                [nameField, parentPopup],
                iconSection,
                colorSection,
                toggleSection,
                policySection,
                affixSection,
                footerSection
            ],
            in: targetWindow,
            preferredInitialFirstResponder: nameField
        )
    }

    private func caption(_ text: String) -> NSTextField { DevTypeTheme.makeFieldCaption(text) }

    private func refreshPickers() {
        let tint = DevTypeTheme.tint(forGroupColorHex: selectedColorHex)
        headerBadge?.setSymbol(selectedSymbol, tint: tint)
        for button in iconButtons {
            button.setSelected(button.symbolName == selectedSymbol, tint: tint)
        }
        for swatch in swatchButtons {
            swatch.setSelected(swatch.colorHex == selectedColorHex)
        }
    }

    func focusNameField() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.view.window?.makeFirstResponder(self.nameField)
        }
    }

    @objc private func iconTapped(_ sender: IconChoiceButton) {
        selectedSymbol = sender.symbolName
        symbolField.stringValue = ""
        validationFeedback.clear()
        refreshPickers()
    }

    @objc private func colorTapped(_ sender: ColorSwatchButton) {
        selectedColorHex = sender.colorHex
        refreshPickers()
    }

    /// Reuses the snippet scope editor: the two lists mean the same thing at both levels, and
    /// a second picker would be a second place for the rule to drift.
    @objc private func editScope() {
        SnippetAppScopeSheet.present(
            from: view.window,
            scope: groupScope,
            loc: loc
        ) { [weak self] result in
            guard let self, let result else { return }
            self.groupScope = result
            let updatedTitle = SnippetAppScopeSummary.chipTitle(
                scope: result, loc: self.loc
            )
            self.scopeButton?.title = updatedTitle
            self.scopeButton?.setAccessibilityValue(updatedTitle)
            self.refreshEffectiveScopePreview()
        }
    }

    private var pendingSymbolFieldText: String? {
        let trimmed = symbolField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    /// Return in the symbol field. Refused unless macOS can actually render the name — a
    /// mistyped symbol would otherwise be stored and draw as nothing in the sidebar, with no
    /// way to tell that from an icon that simply has not loaded.
    @objc private func customSymbolEntered() {
        guard let name = pendingSymbolFieldText else { return }
        guard NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil else {
            showError(loc.s("groupeditor.error.unknownSymbol", name))
            return
        }
        selectedSymbol = name
        symbolField.stringValue = Self.iconChoices.contains(name) ? "" : name
        validationFeedback.clear()
        // Deselects every grid button on its own when the symbol is not one of them.
        refreshPickers()
    }

    @objc private func customColorPicked() {
        selectedColorHex = DevTypeTheme.hexFromColor(colorWell.color)
        refreshPickers()
    }

    @objc private func parentChanged(_ sender: NSPopUpButton) {
        let index = sender.indexOfSelectedItem
        guard parentOptions.indices.contains(index) else { return }
        selectedParentID = parentOptions[index].id
        refreshAffixPreview()
        refreshEffectiveScopePreview()
        rebuildKeyViewLoop()
    }

    @objc private func scopeInheritanceModeChanged() {
        selectedScopeInheritanceMode = scopeInheritanceControl.selectedSegment == 1
            ? .overrideParentScope
            : .inheritAndRestrict
        refreshEffectiveScopePreview()
    }

    private func refreshEffectiveScopePreview() {
        let isSubgroup = selectedParentID != nil
        scopeInheritanceStack?.isHidden = !isSubgroup
        guard isSubgroup else {
            effectiveScopePreviewLabel.stringValue = ""
            effectiveScopePreviewLabel.setAccessibilityValue("")
            return
        }
        let parentOption = parentOptions.first(where: { $0.id == selectedParentID })
        let summary = Self.effectiveScopePreviewText(
            mode: selectedScopeInheritanceMode,
            ownScope: groupScope,
            inheritedScopeGroups: parentOption?.inheritedScopeGroups ?? [],
            ancestorChainDisabled: parentOption?.ancestorChainDisabled ?? false,
            loc: loc
        )
        effectiveScopePreviewLabel.stringValue = summary
        effectiveScopePreviewLabel.setAccessibilityValue(summary)
    }

    /// Computes the live effective-scope preview string for a subgroup given its selected
    /// inheritance mode, its own scope, and the active scope chain of its selected parent.
    static func effectiveScopePreviewText(
        mode: GroupScopeInheritanceMode,
        ownScope: SnippetAppScope,
        inheritedScopeGroups: [SnippetGroup],
        ancestorChainDisabled: Bool,
        loc: LocalizationManager = .shared
    ) -> String {
        let base: String
        switch mode {
        case .overrideParentScope:
            let summary = SnippetAppScopeSummary.chipTitle(scope: ownScope, loc: loc)
            base = loc.s("groupeditor.scopeInheritance.preview.override", summary)
        case .inheritAndRestrict:
            let probeSnippet = SnippetModel(title: "Probe", triggerKeyword: ":probe", replacementText: "")
            let normalizedAncestors: [SnippetGroup] = inheritedScopeGroups.enumerated().map { idx, group in
                var copy = group
                copy.enabled = true
                copy.snippets = []
                copy.parentID = idx == 0 ? nil : inheritedScopeGroups[idx - 1].id
                copy.scopeInheritanceMode = .inheritAndRestrict
                return copy
            }
            let probeGroup = SnippetGroup(
                name: "Probe",
                enabled: true,
                includeApps: ownScope.includeApps,
                excludeApps: ownScope.excludeApps,
                includeWindowTitles: ownScope.includeWindowTitles,
                excludeWindowTitles: ownScope.excludeWindowTitles,
                includeURLs: ownScope.includeURLs,
                excludeURLs: ownScope.excludeURLs,
                snippets: [probeSnippet],
                parentID: normalizedAncestors.last?.id,
                scopeInheritanceMode: .inheritAndRestrict
            )
            let folded = SnippetStore.expandableSnippets(in: normalizedAncestors + [probeGroup])
                .first { $0.id == probeSnippet.id }
            if let folded, !folded.enabled {
                base = loc.s(
                    "groupeditor.scopeInheritance.preview.inherit",
                    loc.s("groupeditor.scopeInheritance.preview.conflict")
                )
            } else if let folded {
                let effectiveScope = SnippetAppScope(
                    includeApps: folded.includeApps,
                    excludeApps: folded.excludeApps,
                    includeWindowTitles: folded.includeWindowTitles
                        + folded.foldedGroupIncludeWindowTitleLayers.flatMap(\.literals),
                    excludeWindowTitles: folded.excludeWindowTitles,
                    includeURLs: folded.includeURLs
                        + folded.foldedGroupIncludeURLLayers.flatMap { $0 },
                    excludeURLs: folded.excludeURLs
                )
                let summary = SnippetAppScopeSummary.chipTitle(scope: effectiveScope, loc: loc)
                base = loc.s("groupeditor.scopeInheritance.preview.inherit", summary)
            } else {
                let summary = SnippetAppScopeSummary.chipTitle(scope: ownScope, loc: loc)
                base = loc.s("groupeditor.scopeInheritance.preview.inherit", summary)
            }
        }
        if ancestorChainDisabled {
            return loc.s("groupeditor.scopeInheritance.preview.ancestorDisabled", base)
        }
        return base
    }

    private var currentInheritedAffixes: (prefix: String, suffix: String) {
        if let option = parentOptions.first(where: { $0.id == selectedParentID }) {
            return option.inheritedAffixes
        }
        return inheritedAffixes
    }

    @objc private func expansionPolicyChanged() {
        refreshExpansionPolicyControls()
    }

    private func selectedDelimiterMode() -> ExpansionDelimiterMode {
        switch expansionModeControl.selectedSegment {
        case 0: return .immediate
        case 2: return .abandonDelimiter
        default: return .keepDelimiter
        }
    }

    private func selectedDelimiterSet() -> DelimiterSet {
        switch delimiterSetControl.selectedSegment {
        case 1: return .whitespaceOnly
        case 2: return .custom(customDelimitersField.stringValue)
        default: return .allNonWord
        }
    }

    private func selectedCaseMode() -> CaseMatchingMode {
        switch caseModeControl.selectedSegment {
        case 1: return .ignoreCase
        case 2: return .adaptToCase
        default: return .caseSensitive
        }
    }

    private func refreshExpansionPolicyControls() {
        let isImmediate = selectedDelimiterMode() == .immediate
        delimiterSetControl.isEnabled = !isImmediate
        let isCustom = !isImmediate && delimiterSetControl.selectedSegment == 2
        customDelimitersField.isHidden = !isCustom
        customDelimitersField.isEnabled = isCustom

        if isImmediate {
            delimiterHelpLabel.stringValue = loc.s("groupeditor.delimiterSet.help.immediate")
        } else {
            switch delimiterSetControl.selectedSegment {
            case 1:
                delimiterHelpLabel.stringValue = loc.s("groupeditor.delimiterSet.help.whitespaceOnly")
            case 2:
                delimiterHelpLabel.stringValue = loc.s("groupeditor.delimiterSet.help.custom")
            default:
                delimiterHelpLabel.stringValue = loc.s("groupeditor.delimiterSet.help.allNonWord")
            }
        }
        rebuildKeyViewLoop()
    }

    func controlTextDidChange(_ obj: Notification) {
        if let field = obj.object as? NSTextField,
           field === prefixField || field === suffixField {
            refreshAffixPreview()
        }
    }

    private func refreshAffixPreview() {
        let ownPrefix = prefixField.stringValue
        let ownSuffix = suffixField.stringValue
        let activeInherited = currentInheritedAffixes
        let hasInherited = !activeInherited.prefix.isEmpty || !activeInherited.suffix.isEmpty
        let composedPrefix = activeInherited.prefix + ownPrefix
        let composedSuffix = ownSuffix + activeInherited.suffix
        let sample = "\(composedPrefix)<trigger>\(composedSuffix)"

        if hasInherited {
            let inheritedDisplay = "\(activeInherited.prefix)…\(activeInherited.suffix)"
            inheritedAffixesLabel.stringValue = loc.s(
                "groupeditor.affixes.inheritedPreview",
                inheritedDisplay,
                sample
            )
            inheritedAffixesLabel.isHidden = false
        } else if !ownPrefix.isEmpty || !ownSuffix.isEmpty {
            inheritedAffixesLabel.stringValue = loc.s("groupeditor.affixes.effectivePreview", sample)
            inheritedAffixesLabel.isHidden = false
        } else {
            inheritedAffixesLabel.stringValue = ""
            inheritedAffixesLabel.isHidden = true
        }
        inheritedAffixesLabel.setAccessibilityValue(inheritedAffixesLabel.stringValue)
    }

    var currentDraft: GroupDraft {
        let policy = Self.expansionPolicyToSave(
            selected: ExpansionPolicy(
                delimiterMode: selectedDelimiterMode(),
                delimiterSet: selectedDelimiterSet()
            ),
            shown: shownExpansionPolicy,
            existing: existing?.expansionPolicy
        )
        let caseMode = Self.caseModeToSave(
            selected: selectedCaseMode(),
            shown: shownCaseMode,
            existing: existing?.caseMode
        )
        return GroupDraft(
            name: nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines),
            symbol: selectedSymbol,
            colorHex: selectedColorHex,
            enabled: enabledSwitch.state == .on,
            includeInQuickSearch: quickSearchSwitch.state == .on,
            scope: groupScope,
            scopeInheritanceMode: selectedScopeInheritanceMode,
            expansionPolicy: policy,
            caseMode: caseMode,
            triggerPrefix: prefixField.stringValue,
            triggerSuffix: suffixField.stringValue,
            parentID: selectedParentID
        )
    }

    var hasUnsavedChanges: Bool {
        guard isViewLoaded, let initialDraft else { return false }
        if let pendingSymbol = pendingSymbolFieldText, pendingSymbol != selectedSymbol {
            return true
        }
        return currentDraft != initialDraft
    }

    func cancelFromKeyboard() { cancelTapped() }

    func submitFromKeyboard() { saveTapped() }

    @objc private func cancelTapped() { onFinish(nil) }

    @objc private func saveTapped() {
        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            showError(loc.s("groupeditor.error.emptyName"))
            return
        }
        if let conflict = validate(name) {
            showError(conflict)
            return
        }
        if let pendingSymbol = pendingSymbolFieldText, pendingSymbol != selectedSymbol {
            guard NSImage(systemSymbolName: pendingSymbol, accessibilityDescription: nil) != nil else {
                showError(loc.s("groupeditor.error.unknownSymbol", pendingSymbol))
                return
            }
            selectedSymbol = pendingSymbol
            symbolField.stringValue = Self.iconChoices.contains(pendingSymbol) ? "" : pendingSymbol
            validationFeedback.clear()
            refreshPickers()
        }
        let policy = Self.expansionPolicyToSave(
            selected: ExpansionPolicy(
                delimiterMode: selectedDelimiterMode(),
                delimiterSet: selectedDelimiterSet()
            ),
            shown: shownExpansionPolicy,
            existing: existing?.expansionPolicy
        )
        let caseMode = Self.caseModeToSave(
            selected: selectedCaseMode(),
            shown: shownCaseMode,
            existing: existing?.caseMode
        )
        let draft = GroupDraft(
            name: name,
            symbol: selectedSymbol,
            colorHex: selectedColorHex,
            enabled: enabledSwitch.state == .on,
            includeInQuickSearch: quickSearchSwitch.state == .on,
            scope: groupScope,
            scopeInheritanceMode: selectedScopeInheritanceMode,
            expansionPolicy: policy,
            caseMode: caseMode,
            triggerPrefix: prefixField.stringValue,
            triggerSuffix: suffixField.stringValue,
            parentID: selectedParentID
        )
        if let error = validateDraft?(draft) {
            showError(error)
            return
        }
        onFinish(draft)
    }

    /// A stored group policy overrides every inheriting snippet's legacy firing rule (for example,
    /// punctuation-started triggers stop firing immediately under `.default`). So the editor only
    /// writes a policy when the user actually changed the controls; otherwise the group keeps
    /// what it had, including no policy at all.
    static func expansionPolicyToSave(
        selected: ExpansionPolicy,
        shown: ExpansionPolicy,
        existing: ExpansionPolicy?
    ) -> ExpansionPolicy? {
        selected == shown ? existing : selected
    }

    /// A stored group `caseMode` overrides every inheriting snippet's legacy `isCaseSensitive` and
    /// `propagateCase` flags. So the editor only writes a case mode when the user changed the
    /// control; otherwise the group keeps what it had, including `nil`.
    static func caseModeToSave(
        selected: CaseMatchingMode,
        shown: CaseMatchingMode,
        existing: CaseMatchingMode?
    ) -> CaseMatchingMode? {
        selected == shown ? existing : selected
    }

    private func showError(_ message: String) {
        validationFeedback.showError(message)
        view.layoutSubtreeIfNeeded()
        if !DevTypeAccessibility.reduceMotion {
            let animation = CAKeyframeAnimation(keyPath: "transform.translation.x")
            animation.values = [0, -6, 5, -3, 2, 0]
            animation.duration = 0.32
            nameField.wantsLayer = true
            nameField.layer?.add(animation, forKey: "devtype.shake")
        }
    }
}
