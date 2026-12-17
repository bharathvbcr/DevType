import AppKit
import ExpanderEngine

final class BulkFindReplaceKeyablePanel: FormKeyablePanel {
    override var canBecomeMain: Bool { false }
}

/// Target scope selectable inside `BulkFindReplaceSheet`.
enum BulkFindReplaceScope: Int, CaseIterable, Equatable {
    case selected = 0
    case currentGroup = 1
    case allSnippets = 2
}

/// Snapshot of candidate snippet pools captured when opening `BulkFindReplaceSheet`.
struct BulkFindReplaceScopeContext: Equatable {
    let selectedSnippets: [SnippetModel]
    let currentGroupSnippets: [SnippetModel]
    let currentGroupName: String?
    let allSnippets: [SnippetModel]
    let defaultScope: BulkFindReplaceScope

    init(
        selectedSnippets: [SnippetModel],
        currentGroupSnippets: [SnippetModel],
        currentGroupName: String?,
        allSnippets: [SnippetModel],
        defaultScope: BulkFindReplaceScope? = nil
    ) {
        self.selectedSnippets = selectedSnippets
        self.currentGroupSnippets = currentGroupSnippets
        self.currentGroupName = currentGroupName
        self.allSnippets = allSnippets
        if let defaultScope {
            self.defaultScope = defaultScope
        } else if !selectedSnippets.isEmpty {
            self.defaultScope = .selected
        } else if currentGroupName != nil {
            self.defaultScope = .currentGroup
        } else {
            self.defaultScope = .allSnippets
        }
    }

    func snippets(for scope: BulkFindReplaceScope) -> [SnippetModel] {
        switch scope {
        case .selected:
            return selectedSnippets
        case .currentGroup:
            return currentGroupSnippets
        case .allSnippets:
            return allSnippets
        }
    }

    func isAvailable(_ scope: BulkFindReplaceScope) -> Bool {
        switch scope {
        case .selected:
            return !selectedSnippets.isEmpty
        case .currentGroup:
            return currentGroupName != nil
        case .allSnippets:
            return true
        }
    }
}

/// Confirmed options returned by `BulkFindReplaceSheet`.
struct BulkFindReplaceOptions: Equatable {
    var scope: BulkFindReplaceScope
    var findText: String
    var replaceText: String
    var isCaseSensitive: Bool
    var isWholeWord: Bool
    var isRegex: Bool
}

/// Reason an ineligible snippet is skipped during bulk find and replace.
enum BulkFindReplaceSkipReason: Equatable, Hashable {
    case secret
    case image
    case aiTransform
    case rtfd

    var localizationKey: String {
        switch self {
        case .secret:
            return "manager.bulk.findReplace.skip.secret"
        case .image:
            return "manager.bulk.findReplace.skip.image"
        case .aiTransform:
            return "manager.bulk.findReplace.skip.aiTransform"
        case .rtfd:
            return "manager.bulk.findReplace.skip.rtfd"
        }
    }
}

/// Per-snippet preview state rendered in `BulkFindReplaceSheet`.
enum BulkFindReplacePreviewState: Equatable {
    case changed(matchCount: Int, beforeExcerpt: String, afterExcerpt: String)
    case unchanged
    case skipped(BulkFindReplaceSkipReason)
}

/// One row in the live preview list for `BulkFindReplaceSheet`.
struct BulkFindReplacePreviewRow: Equatable {
    let snippetID: UUID
    let title: String
    let state: BulkFindReplacePreviewState
}

/// Pure planning model for bulk find and replace across plain-text and Markdown snippet bodies.
///
/// Only snippets with `effectiveContentFormat == .plainText` or `.markdown` (and none of
/// `isSecret`, `isImageSnippet`, `isAITransformSnippet`, or `isRTFDFormatted`) are eligible.
/// Keychain secrets are never read or displayed, and `.rtfd` snippets are never overwritten.
struct BulkFindReplacePlan: Equatable {
    let rows: [BulkFindReplacePreviewRow]
    let changedCount: Int
    let totalMatchCount: Int
    let skippedCount: Int
    let skippedBreakdown: [BulkFindReplaceSkipReason: Int]
    let replacementsByID: [UUID: String]
    let regexError: String?
    let canApply: Bool

    /// Returns the skip reason if `snippet` is ineligible for bulk body find and replace, or `nil`
    /// when `snippet.replacementText` may be searched and updated safely.
    static func skipReason(for snippet: SnippetModel) -> BulkFindReplaceSkipReason? {
        if snippet.isSecret {
            return .secret
        }
        if snippet.isImageSnippet {
            return .image
        }
        if snippet.isAITransformSnippet {
            return .aiTransform
        }
        if snippet.isRTFDFormatted || snippet.effectiveContentFormat == .rtfd {
            return .rtfd
        }
        switch snippet.effectiveContentFormat {
        case .plainText, .markdown:
            return nil
        case .rtfd:
            return .rtfd
        }
    }

    static func compileRegex(
        findText: String,
        isCaseSensitive: Bool,
        isWholeWord: Bool,
        isRegex: Bool
    ) throws -> NSRegularExpression {
        let pattern: String
        if isRegex {
            pattern = findText
        } else {
            let escaped = NSRegularExpression.escapedPattern(for: findText)
            pattern = isWholeWord ? "(?<!\\w)\(escaped)(?!\\w)" : escaped
        }
        let options: NSRegularExpression.Options = isCaseSensitive ? [] : [.caseInsensitive]
        return try NSRegularExpression(pattern: pattern, options: options)
    }

    static func makeExcerpts(
        original: String,
        updated: String,
        firstMatchRange: NSRange,
        firstReplacementLength: Int,
        maxLength: Int = 56
    ) -> (before: String, after: String) {
        let before = excerpt(in: original, focusRange: firstMatchRange, maxLength: maxLength)
        let afterRange = NSRange(location: firstMatchRange.location, length: max(0, firstReplacementLength))
        let after = excerpt(in: updated, focusRange: afterRange, maxLength: maxLength)
        return (before: before, after: after)
    }

    private static func excerpt(in text: String, focusRange: NSRange, maxLength: Int) -> String {
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")

        guard normalized.count > maxLength, maxLength > 6 else {
            return normalized
        }

        let nsText = text as NSString
        let safeLocation = min(max(0, focusRange.location), nsText.length)
        let safeLength = min(max(0, focusRange.length), nsText.length - safeLocation)
        let clampedNSRange = NSRange(location: safeLocation, length: safeLength)

        let focusStartOffset: Int
        let focusCharLength: Int
        if let swiftRange = Range(clampedNSRange, in: text) {
            focusStartOffset = text.distance(from: text.startIndex, to: swiftRange.lowerBound)
            focusCharLength = text.distance(from: swiftRange.lowerBound, to: swiftRange.upperBound)
        } else {
            focusStartOffset = 0
            focusCharLength = 0
        }

        let totalCount = normalized.count
        let clampedStart = min(focusStartOffset, totalCount)
        let leadingContext = max(10, (maxLength - min(focusCharLength, maxLength / 2)) / 2)
        var windowStart = max(0, clampedStart - leadingContext)
        var windowEnd = min(totalCount, windowStart + maxLength)
        if windowEnd - windowStart < maxLength {
            windowStart = max(0, windowEnd - maxLength)
        }
        windowEnd = min(totalCount, windowStart + maxLength)

        let startIndex = normalized.index(normalized.startIndex, offsetBy: windowStart)
        let endIndex = normalized.index(normalized.startIndex, offsetBy: windowEnd)
        let slice = String(normalized[startIndex..<endIndex])
        let prefix = windowStart > 0 ? "…" : ""
        let suffix = windowEnd < totalCount ? "…" : ""
        return prefix + slice + suffix
    }

    static func make(
        snippets: [SnippetModel],
        findText: String,
        replaceText: String,
        isCaseSensitive: Bool,
        isWholeWord: Bool,
        isRegex: Bool
    ) -> BulkFindReplacePlan {
        var changedRows: [BulkFindReplacePreviewRow] = []
        var skippedRows: [BulkFindReplacePreviewRow] = []
        var skippedBreakdown: [BulkFindReplaceSkipReason: Int] = [:]
        var replacementsByID: [UUID: String] = [:]
        var totalMatchCount = 0

        let compiledRegex: NSRegularExpression?
        let regexError: String?
        if findText.isEmpty {
            compiledRegex = nil
            regexError = nil
        } else {
            do {
                compiledRegex = try compileRegex(
                    findText: findText,
                    isCaseSensitive: isCaseSensitive,
                    isWholeWord: isWholeWord,
                    isRegex: isRegex
                )
                regexError = nil
            } catch {
                compiledRegex = nil
                regexError = error.localizedDescription
            }
        }

        let template = isRegex
            ? replaceText
            : NSRegularExpression.escapedTemplate(for: replaceText)

        for snippet in snippets {
            if let reason = skipReason(for: snippet) {
                skippedBreakdown[reason, default: 0] += 1
                skippedRows.append(BulkFindReplacePreviewRow(
                    snippetID: snippet.id,
                    title: snippet.displayTitle,
                    state: .skipped(reason)
                ))
                continue
            }

            guard let regex = compiledRegex else { continue }
            let original = snippet.replacementText
            let fullRange = NSRange(location: 0, length: (original as NSString).length)
            let matches = regex.matches(in: original, options: [], range: fullRange)
            guard let firstMatch = matches.first else { continue }

            let updated = regex.stringByReplacingMatches(
                in: original,
                options: [],
                range: fullRange,
                withTemplate: template
            )
            guard updated != original else { continue }

            let firstReplacement = regex.replacementString(
                for: firstMatch,
                in: original,
                offset: 0,
                template: template
            )
            let excerpts = makeExcerpts(
                original: original,
                updated: updated,
                firstMatchRange: firstMatch.range,
                firstReplacementLength: (firstReplacement as NSString).length
            )

            totalMatchCount += matches.count
            replacementsByID[snippet.id] = updated
            changedRows.append(BulkFindReplacePreviewRow(
                snippetID: snippet.id,
                title: snippet.displayTitle,
                state: .changed(
                    matchCount: matches.count,
                    beforeExcerpt: excerpts.before,
                    afterExcerpt: excerpts.after
                )
            ))
        }

        let rows = changedRows + skippedRows
        let changedCount = changedRows.count
        let skippedCount = skippedRows.count
        let canApply = !findText.isEmpty && regexError == nil && changedCount > 0

        return BulkFindReplacePlan(
            rows: rows,
            changedCount: changedCount,
            totalMatchCount: totalMatchCount,
            skippedCount: skippedCount,
            skippedBreakdown: skippedBreakdown,
            replacementsByID: replacementsByID,
            regexError: regexError,
            canApply: canApply
        )
    }
}

/// Crimson Glass modal sheet for previewed, undoable bulk find and replace across plain-text
/// and Markdown snippet bodies.
enum BulkFindReplaceSheet {
    /// Sized once here so the panel, its glass container and the size lock can never disagree.
    static let panelSize = NSSize(width: 520, height: 520)

    private static let presenter = ModalSheetPresenter(context: "BulkFindReplace")

    static var isOpen: Bool { presenter.isOpen }

    static func present(
        from hostWindow: NSWindow?,
        context: BulkFindReplaceScopeContext,
        loc: LocalizationManager = .shared,
        completion: @escaping (BulkFindReplaceOptions?) -> Void
    ) {
        if presenter.isOpen { return }
        let panel = BulkFindReplaceKeyablePanel(
            contentRect: NSRect(origin: .zero, size: panelSize),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        let panelTitle = loc.s("manager.bulk.findReplace.title")
        panel.title = panelTitle
        panel.setAccessibilityTitle(panelTitle)
        panel.setAccessibilityLabel(panelTitle)

        let controller = BulkFindReplaceController(
            context: context,
            loc: loc,
            onFinish: { result in
                presenter.dismiss {
                    completion(result)
                }
            }
        )
        panel.contentView = controller.view
        // Fixed-size sheet: long snippet bodies truncate inside preview rows,
        // never resize the panel. See `dtLockContentSize`.
        panel.dtLockContentSize(panelSize)
        controller.rebuildKeyViewLoop(in: panel)
        panel.submitHandler = { [weak controller] in
            controller?.submitFromKeyboard()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelFromKeyboard()
        }

        presenter.present(
            window: panel,
            controller: controller,
            from: hostWindow,
            teardown: { [weak controller] in
                controller?.announcementCoordinator.reset()
            },
            initialFocus: {
                controller.focusFindField()
            }
        )
    }

    static func dismiss() {
        presenter.dismiss()
    }
}

// MARK: - Recessed preview container

private final class BulkFindReplacePreviewWellView: NSView {
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        translatesAutoresizingMaskIntoConstraints = false
        layer?.cornerRadius = DevTypeTheme.Radius.control
        applyAppearance()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        dtPerformWithEffectiveAppearance {
            layer?.backgroundColor = DevTypeTheme.editorWellBackground.cgColor
            layer?.borderWidth = 1
            layer?.borderColor = DevTypeTheme.subtleControlBorder.cgColor
        }
    }
}

// MARK: - Preview row cell

private final class BulkFindReplacePreviewCellView: NSTableCellView {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("BulkFindReplacePreviewCell")

    private let titleLabel = DevTypeTheme.makeLabel(
        "",
        style: .body,
        weight: .medium,
        color: DevTypeTheme.textPrimary
    )
    private let badge = PillBadgeView(
        text: "",
        tint: DevTypeTheme.accentBright,
        style: .caption2,
        weight: .semibold,
        truncates: true
    )
    private let beforeLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .regular,
        family: .monospaced,
        color: DevTypeTheme.textTertiary
    )
    private let arrowLabel = DevTypeTheme.makeLabel(
        "→",
        style: .caption2,
        weight: .regular,
        color: DevTypeTheme.textTertiary
    )
    private let afterLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        family: .monospaced,
        color: DevTypeTheme.textPrimary
    )
    private let excerptStack = NSStackView()
    private let separator = DevTypeTheme.makeHairline()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        identifier = Self.reuseIdentifier

        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        badge.maximumWidth = 170

        beforeLabel.translatesAutoresizingMaskIntoConstraints = false
        beforeLabel.lineBreakMode = .byTruncatingTail
        beforeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        arrowLabel.translatesAutoresizingMaskIntoConstraints = false
        arrowLabel.setContentHuggingPriority(.required, for: .horizontal)
        arrowLabel.setContentCompressionResistancePriority(.required, for: .horizontal)

        afterLabel.translatesAutoresizingMaskIntoConstraints = false
        afterLabel.lineBreakMode = .byTruncatingTail
        afterLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        excerptStack.orientation = .horizontal
        excerptStack.alignment = .centerY
        excerptStack.spacing = 6
        excerptStack.translatesAutoresizingMaskIntoConstraints = false
        excerptStack.addArrangedSubview(beforeLabel)
        excerptStack.addArrangedSubview(arrowLabel)
        excerptStack.addArrangedSubview(afterLabel)

        addSubview(titleLabel)
        addSubview(badge)
        addSubview(excerptStack)
        addSubview(separator)

        NSLayoutConstraint.activate([
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: badge.leadingAnchor, constant: -8),

            badge.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            badge.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),

            excerptStack.topAnchor.constraint(equalTo: titleLabel.bottomAnchor, constant: 4),
            excerptStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            excerptStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -12),
            excerptStack.bottomAnchor.constraint(lessThanOrEqualTo: separator.topAnchor, constant: -6),

            separator.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(row: BulkFindReplacePreviewRow, showSeparator: Bool, loc: LocalizationManager) {
        titleLabel.stringValue = row.title
        separator.isHidden = !showSeparator

        let accessibilitySummary: String
        switch row.state {
        case .changed(let matchCount, let beforeExcerpt, let afterExcerpt):
            titleLabel.textColor = DevTypeTheme.textPrimary
            let matchBadgeText = loc.p("manager.bulk.findReplace.matchBadge", count: matchCount, matchCount)
            badge.update(text: matchBadgeText, tint: DevTypeTheme.accentBright)
            badge.isHidden = false
            beforeLabel.stringValue = beforeExcerpt
            afterLabel.stringValue = afterExcerpt
            beforeLabel.isHidden = false
            arrowLabel.isHidden = false
            afterLabel.isHidden = false
            excerptStack.isHidden = false
            accessibilitySummary = "\(row.title), \(matchBadgeText): \(beforeExcerpt) → \(afterExcerpt)"

        case .unchanged:
            titleLabel.textColor = DevTypeTheme.textSecondary
            badge.isHidden = true
            excerptStack.isHidden = true
            accessibilitySummary = row.title

        case .skipped(let reason):
            titleLabel.textColor = DevTypeTheme.textSecondary
            let reasonText = loc.s(reason.localizationKey)
            badge.update(text: reasonText, tint: DevTypeTheme.statusGray)
            badge.isHidden = false
            beforeLabel.stringValue = loc.s("manager.bulk.findReplace.skip.untouched")
            beforeLabel.isHidden = false
            arrowLabel.isHidden = true
            afterLabel.isHidden = true
            excerptStack.isHidden = false
            accessibilitySummary = "\(row.title): \(reasonText)"
        }
        dtApplyRowAccessibility(RowAccessibilityDescriptor(role: .row, label: accessibilitySummary))
    }
}

// MARK: - Controller

final class BulkFindReplaceController:
    AccessiblePanelController,
    NSTextFieldDelegate,
    NSTableViewDataSource,
    NSTableViewDelegate {
    private let context: BulkFindReplaceScopeContext
    private let loc: LocalizationManager
    private let onFinish: (BulkFindReplaceOptions?) -> Void

    let scopeControl: NSSegmentedControl
    let findField = GlassTextField()
    let replaceField = GlassTextField()
    let caseSensitiveCheckbox: NSButton
    let wholeWordCheckbox: NSButton
    let regexCheckbox: NSButton
    let regexErrorLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.accentBright,
        wrapping: true
    )
    let previewSummaryLabel = DevTypeTheme.makeLabel(
        "",
        style: .caption2,
        weight: .medium,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let previewTableView = NSTableView()
    let cancelButton: CapsuleButton
    let applyButton: CapsuleButton

    private(set) var selectedScope: BulkFindReplaceScope
    private(set) var currentPlan: BulkFindReplacePlan

    override var keyViewLoopSections: [[NSView]] {
        [
            [scopeControl],
            [findField, replaceField],
            [caseSensitiveCheckbox, wholeWordCheckbox, regexCheckbox],
            [previewTableView],
            [cancelButton, applyButton]
        ]
    }

    override var preferredInitialFocusView: NSView? {
        findField
    }

    init(
        context: BulkFindReplaceScopeContext,
        loc: LocalizationManager,
        announcementCoordinator: VoiceOverAnnouncementCoordinator = VoiceOverAnnouncementCoordinator(),
        onFinish: @escaping (BulkFindReplaceOptions?) -> Void
    ) {
        self.context = context
        self.loc = loc
        self.onFinish = onFinish
        self.selectedScope = context.defaultScope

        let scopeLabels = [
            loc.s("manager.bulk.findReplace.scope.selected"),
            loc.s("manager.bulk.findReplace.scope.currentGroup"),
            loc.s("manager.bulk.findReplace.scope.all")
        ]
        self.scopeControl = DevTypeTheme.makeSegmentedControl(
            labels: scopeLabels,
            trackingMode: .selectOne,
            target: nil,
            action: nil,
            style: .caption2,
            weight: .medium
        )
        self.caseSensitiveCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.caseSensitive"),
            target: nil,
            action: nil
        )
        self.wholeWordCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.wholeWord"),
            target: nil,
            action: nil
        )
        self.regexCheckbox = DevTypeTheme.makeButton(
            checkboxWithTitle: loc.s("manager.bulk.findReplace.regex"),
            target: nil,
            action: nil
        )
        self.cancelButton = CapsuleButton(title: loc.s("common.cancel"), style: .secondary)
        self.applyButton = CapsuleButton(title: loc.s("manager.bulk.findReplace.applyDisabled"), style: .primary)
        self.currentPlan = BulkFindReplacePlan.make(
            snippets: context.snippets(for: context.defaultScope),
            findText: "",
            replaceText: "",
            isCaseSensitive: false,
            isWholeWord: false,
            isRegex: false
        )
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
        glass.frame = NSRect(origin: .zero, size: BulkFindReplaceSheet.panelSize)
        let root = glass.contentView
        let sheetScroll = ThemedSheetScrollContainer()
        root.addSubview(sheetScroll)
        let body = sheetScroll.bodyView
        let footer = sheetScroll.footerView

        // Header
        let headerLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.findReplace.title"),
            style: .headline,
            weight: .bold,
            color: DevTypeTheme.textPrimary
        )
        headerLabel.translatesAutoresizingMaskIntoConstraints = false

        let subtitleLabel = DevTypeTheme.makeLabel(
            loc.s("manager.bulk.findReplace.subtitle"),
            style: .caption2,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = false
        subtitleLabel.maximumNumberOfLines = 2

        body.addSubview(headerLabel)
        body.addSubview(subtitleLabel)

        // Scope selector
        let scopeCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.scopeLabel"))
        scopeControl.translatesAutoresizingMaskIntoConstraints = false
        scopeControl.segmentStyle = .rounded
        scopeControl.target = self
        scopeControl.action = #selector(scopeChanged)
        scopeControl.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.scope"))
        for scope in BulkFindReplaceScope.allCases {
            scopeControl.setEnabled(context.isAvailable(scope), forSegment: scope.rawValue)
        }
        scopeControl.selectedSegment = selectedScope.rawValue

        body.addSubview(scopeCaption)
        body.addSubview(scopeControl)

        // Find & Replace inputs
        let findCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.findLabel"))
        findField.placeholderString = loc.s("manager.bulk.findReplace.findPlaceholder")
        findField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        findField.delegate = self
        findField.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.find"))

        let replaceCaption = DevTypeTheme.makeFieldCaption(loc.s("manager.bulk.findReplace.replaceLabel"))
        replaceField.placeholderString = loc.s("manager.bulk.findReplace.replacePlaceholder")
        replaceField.dtBindFont(style: .body, weight: .regular, family: .monospaced)
        replaceField.delegate = self
        replaceField.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.replace"))

        let findColumn = NSStackView(views: [findCaption, findField])
        findColumn.orientation = .vertical
        findColumn.alignment = .leading
        findColumn.spacing = 4
        findColumn.translatesAutoresizingMaskIntoConstraints = false

        let replaceColumn = NSStackView(views: [replaceCaption, replaceField])
        replaceColumn.orientation = .vertical
        replaceColumn.alignment = .leading
        replaceColumn.spacing = 4
        replaceColumn.translatesAutoresizingMaskIntoConstraints = false

        let fieldsRow = NSStackView(views: [findColumn, replaceColumn])
        fieldsRow.orientation = .horizontal
        fieldsRow.distribution = .fillEqually
        fieldsRow.spacing = 12
        fieldsRow.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(fieldsRow)

        // Matching option toggles
        for checkbox in [caseSensitiveCheckbox, wholeWordCheckbox, regexCheckbox] {
            checkbox.translatesAutoresizingMaskIntoConstraints = false
            checkbox.state = .off
            checkbox.target = self
            checkbox.action = #selector(optionToggled)
        }
        let optionsRow = NSStackView(views: [caseSensitiveCheckbox, wholeWordCheckbox, regexCheckbox])
        optionsRow.orientation = .horizontal
        optionsRow.alignment = .centerY
        optionsRow.spacing = 14
        optionsRow.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(optionsRow)

        // Inline regex error label
        regexErrorLabel.translatesAutoresizingMaskIntoConstraints = false
        regexErrorLabel.maximumNumberOfLines = 2
        regexErrorLabel.isHidden = true
        body.addSubview(regexErrorLabel)

        // Live preview header + recessed scrollable list
        previewSummaryLabel.translatesAutoresizingMaskIntoConstraints = false
        previewSummaryLabel.maximumNumberOfLines = 2
        body.addSubview(previewSummaryLabel)

        let previewWell = BulkFindReplacePreviewWellView()
        let scrollView = NSScrollView()
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder

        previewTableView.headerView = nil
        previewTableView.backgroundColor = .clear
        previewTableView.selectionHighlightStyle = .none
        previewTableView.intercellSpacing = .zero
        previewTableView.dtBindRowHeight(base: 54)
        previewTableView.dataSource = self
        previewTableView.delegate = self
        previewTableView.setAccessibilityLabel(loc.s("manager.bulk.findReplace.ax.preview"))

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("preview"))
        column.resizingMask = .autoresizingMask
        previewTableView.addTableColumn(column)
        scrollView.documentView = previewTableView

        previewWell.addSubview(scrollView)
        body.addSubview(previewWell)

        // Footer
        let hairline = DevTypeTheme.makeHairline()
        footer.addSubview(hairline)

        cancelButton.target = self
        cancelButton.action = #selector(cancelTapped)
        cancelButton.keyEquivalent = "\u{1b}"

        applyButton.target = self
        applyButton.action = #selector(applyTapped)
        applyButton.keyEquivalent = "\r"

        footer.addSubview(cancelButton)
        footer.addSubview(applyButton)

        let bodyFillViewportHeight = body.heightAnchor.constraint(
            greaterThanOrEqualTo: sheetScroll.scrollView.contentView.heightAnchor
        )
        bodyFillViewportHeight.priority = .defaultLow

        NSLayoutConstraint.activate([
            sheetScroll.topAnchor.constraint(equalTo: root.topAnchor),
            sheetScroll.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            sheetScroll.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            sheetScroll.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            bodyFillViewportHeight,

            headerLabel.topAnchor.constraint(equalTo: body.topAnchor, constant: 20),
            headerLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            headerLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            subtitleLabel.topAnchor.constraint(equalTo: headerLabel.bottomAnchor, constant: 4),
            subtitleLabel.leadingAnchor.constraint(equalTo: headerLabel.leadingAnchor),
            subtitleLabel.trailingAnchor.constraint(equalTo: headerLabel.trailingAnchor),

            scopeCaption.topAnchor.constraint(equalTo: subtitleLabel.bottomAnchor, constant: 14),
            scopeCaption.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            scopeCaption.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            scopeControl.topAnchor.constraint(equalTo: scopeCaption.bottomAnchor, constant: 4),
            scopeControl.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            scopeControl.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),

            fieldsRow.topAnchor.constraint(equalTo: scopeControl.bottomAnchor, constant: 14),
            fieldsRow.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            fieldsRow.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            findField.widthAnchor.constraint(equalTo: findColumn.widthAnchor),
            replaceField.widthAnchor.constraint(equalTo: replaceColumn.widthAnchor),

            optionsRow.topAnchor.constraint(equalTo: fieldsRow.bottomAnchor, constant: 12),
            optionsRow.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            optionsRow.trailingAnchor.constraint(lessThanOrEqualTo: body.trailingAnchor, constant: -20),

            regexErrorLabel.topAnchor.constraint(equalTo: optionsRow.bottomAnchor, constant: 6),
            regexErrorLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            regexErrorLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            previewSummaryLabel.topAnchor.constraint(equalTo: regexErrorLabel.bottomAnchor, constant: 8),
            previewSummaryLabel.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            previewSummaryLabel.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),

            previewWell.topAnchor.constraint(equalTo: previewSummaryLabel.bottomAnchor, constant: 6),
            previewWell.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: 20),
            previewWell.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -20),
            previewWell.heightAnchor.constraint(greaterThanOrEqualToConstant: 150),
            previewWell.bottomAnchor.constraint(equalTo: body.bottomAnchor, constant: -14),

            scrollView.topAnchor.constraint(equalTo: previewWell.topAnchor, constant: 2),
            scrollView.leadingAnchor.constraint(equalTo: previewWell.leadingAnchor, constant: 2),
            scrollView.trailingAnchor.constraint(equalTo: previewWell.trailingAnchor, constant: -2),
            scrollView.bottomAnchor.constraint(equalTo: previewWell.bottomAnchor, constant: -2),

            hairline.topAnchor.constraint(equalTo: footer.topAnchor),
            hairline.leadingAnchor.constraint(equalTo: footer.leadingAnchor, constant: 16),
            hairline.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -16),

            cancelButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            cancelButton.trailingAnchor.constraint(equalTo: applyButton.leadingAnchor, constant: -10),
            cancelButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16),
            applyButton.topAnchor.constraint(equalTo: hairline.bottomAnchor, constant: 12),
            applyButton.trailingAnchor.constraint(equalTo: footer.trailingAnchor, constant: -20),
            applyButton.bottomAnchor.constraint(equalTo: footer.bottomAnchor, constant: -16)
        ])

        view = glass
        refreshPreview(announce: false)
    }

    func focusFindField() {
        rebuildKeyViewLoop()
        if !focusInitialControl() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.view.window?.makeFirstResponder(self.findField)
            }
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        refreshPreview()
    }

    @objc func scopeChanged() {
        if let scope = BulkFindReplaceScope(rawValue: scopeControl.selectedSegment),
           context.isAvailable(scope) {
            selectedScope = scope
        }
        refreshPreview()
    }

    @objc func optionToggled() {
        refreshPreview()
    }

    func refreshPreview(announce: Bool = true) {
        let isRegex = regexCheckbox.state == .on
        setControlEnabled(wholeWordCheckbox, isEnabled: !isRegex)

        let plan = BulkFindReplacePlan.make(
            snippets: context.snippets(for: selectedScope),
            findText: findField.stringValue,
            replaceText: replaceField.stringValue,
            isCaseSensitive: caseSensitiveCheckbox.state == .on,
            isWholeWord: !isRegex && wholeWordCheckbox.state == .on,
            isRegex: isRegex
        )
        currentPlan = plan

        if let regexError = plan.regexError {
            regexErrorLabel.stringValue = loc.s("manager.bulk.findReplace.regexError", regexError)
            setViewVisibility(regexErrorLabel, isHidden: false)
        } else {
            regexErrorLabel.stringValue = ""
            setViewVisibility(regexErrorLabel, isHidden: true)
        }

        if plan.regexError != nil {
            previewSummaryLabel.stringValue = loc.s("manager.bulk.findReplace.summary.invalidRegex")
        } else if findField.stringValue.isEmpty {
            if plan.skippedCount > 0 {
                previewSummaryLabel.stringValue = loc.p(
                    "manager.bulk.findReplace.summary.emptyWithSkipped",
                    count: plan.skippedCount,
                    plan.skippedCount
                )
            } else {
                previewSummaryLabel.stringValue = loc.s("manager.bulk.findReplace.summary.empty")
            }
        } else if plan.changedCount == 0 {
            if plan.skippedCount > 0 {
                previewSummaryLabel.stringValue = loc.p(
                    "manager.bulk.findReplace.summary.noMatchesWithSkipped",
                    count: plan.skippedCount,
                    plan.skippedCount
                )
            } else {
                previewSummaryLabel.stringValue = loc.s("manager.bulk.findReplace.summary.noMatches")
            }
        } else if plan.skippedCount > 0 {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.findReplace.summary.matchesWithSkipped",
                plan.totalMatchCount,
                plan.changedCount,
                plan.skippedCount
            )
        } else {
            previewSummaryLabel.stringValue = loc.s(
                "manager.bulk.findReplace.summary.matches",
                plan.totalMatchCount,
                plan.changedCount
            )
        }

        if plan.canApply {
            applyButton.title = loc.p("manager.bulk.findReplace.apply", count: plan.changedCount, plan.changedCount)
        } else {
            applyButton.title = loc.s("manager.bulk.findReplace.applyDisabled")
        }
        setControlEnabled(applyButton, isEnabled: plan.canApply)
        previewTableView.reloadData()
        rebuildKeyViewLoop()

        if announce {
            let spoken = plan.regexError != nil ? regexErrorLabel.stringValue : previewSummaryLabel.stringValue
            announcementCoordinator.announceCoalesced(spoken)
        }
    }

    func cancelFromKeyboard() {
        cancelTapped()
    }

    func submitFromKeyboard() {
        guard currentPlan.canApply else { return }
        applyTapped()
    }

    @objc private func cancelTapped() {
        onFinish(nil)
    }

    @objc private func applyTapped() {
        guard currentPlan.canApply else { return }
        let isRegex = regexCheckbox.state == .on
        onFinish(BulkFindReplaceOptions(
            scope: selectedScope,
            findText: findField.stringValue,
            replaceText: replaceField.stringValue,
            isCaseSensitive: caseSensitiveCheckbox.state == .on,
            isWholeWord: !isRegex && wholeWordCheckbox.state == .on,
            isRegex: isRegex
        ))
    }

    // MARK: - NSTableViewDataSource / NSTableViewDelegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        currentPlan.rows.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard currentPlan.rows.indices.contains(row) else { return nil }
        let cell = (tableView.makeView(
            withIdentifier: BulkFindReplacePreviewCellView.reuseIdentifier,
            owner: self
        ) as? BulkFindReplacePreviewCellView) ?? BulkFindReplacePreviewCellView()
        cell.configure(
            row: currentPlan.rows[row],
            showSeparator: row < currentPlan.rows.count - 1,
            loc: loc
        )
        return cell
    }
}
