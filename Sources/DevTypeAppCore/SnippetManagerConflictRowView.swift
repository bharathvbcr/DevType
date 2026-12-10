import AppKit
import ExpanderEngine

/// Tracks an in-progress inline trigger edit so a background or other-group conflict update
/// can restore keyboard focus, unsaved text, and cursor selection without interrupting typing.
struct ActiveInlineConflictEdit: Equatable {
    let targetKey: ConflictSnippetTargetKey
    var draftText: String
    var selectedRange: NSRange?
}

/// Group header row for one `TriggerConflict` inside Snippet Manager's Conflict Resolution Mode.
final class ConflictGroupHeaderView: NSView {
    private let loc = LocalizationManager.shared

    init(row: ConflictResolverSnapshot.Row) {
        super.init(frame: .zero)

        let card = GlassCardView(tint: DevTypeTheme.statusOrange.withAlphaComponent(0.08))
        card.translatesAutoresizingMaskIntoConstraints = false
        addSubview(card)
        let content = card.contentView

        let explanationText = Self.ruleBadgeText(for: row.conflict, loc: loc)
        let ruleBadge = PillBadgeView(
            text: explanationText,
            tint: DevTypeTheme.statusOrange,
            showsDot: row.conflict.kind != .emptyTrigger
        )
        ruleBadge.translatesAutoresizingMaskIntoConstraints = false
        ruleBadge.heightAnchor.constraint(
            equalToConstant: ConflictResolverLayout.headerRowHeight
        ).isActive = true

        let detailText = Self.conflictDetailText(for: row.conflict)
        let detailLabel = DevTypeTheme.makeLabel(
            detailText,
            font: DevTypeTheme.mono(10.5, .medium),
            color: DevTypeTheme.textSecondary
        )
        detailLabel.lineBreakMode = .byTruncatingMiddle
        detailLabel.translatesAutoresizingMaskIntoConstraints = false
        detailLabel.isHidden = detailText.isEmpty
        detailLabel.toolTip = detailText.isEmpty ? nil : detailText

        let affectedText = loc.p(
            "conflict.resolver.affected",
            count: row.affectedSnippetCount,
            row.affectedSnippetCount
        )
        let countBadge = PillBadgeView(
            text: affectedText,
            tint: DevTypeTheme.textTertiary,
            showsDot: false
        )
        countBadge.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(ruleBadge)
        content.addSubview(detailLabel)
        content.addSubview(countBadge)

        NSLayoutConstraint.activate([
            card.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            card.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            card.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            card.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -2),

            ruleBadge.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            ruleBadge.centerYAnchor.constraint(equalTo: content.centerYAnchor),

            detailLabel.leadingAnchor.constraint(equalTo: ruleBadge.trailingAnchor, constant: 8),
            detailLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor),
            detailLabel.trailingAnchor.constraint(lessThanOrEqualTo: countBadge.leadingAnchor, constant: -8),

            countBadge.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            countBadge.centerYAnchor.constraint(equalTo: content.centerYAnchor),
        ])

        ruleBadge.setAccessibilityElement(false)
        detailLabel.setAccessibilityElement(false)
        countBadge.setAccessibilityElement(false)
        setAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role.group)
        let spokenHeader = detailText.isEmpty
            ? loc.s("conflict.resolver.ax.header", explanationText, affectedText)
            : loc.s("conflict.resolver.ax.header", "\(explanationText) (\(detailText))", affectedText)
        setAccessibilityLabel(spokenHeader)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    static func ruleBadgeText(
        for conflict: SnippetStore.TriggerConflict,
        loc: LocalizationManager
    ) -> String {
        switch conflict.kind {
        case .emptyTrigger:
            return loc.s("conflict.issue.empty")
        case .duplicateTrigger:
            return loc.s("conflict.winner.exact")
        case .caseShadow:
            return loc.s("conflict.winner.case")
        case .prefixShadow:
            return loc.s("conflict.winner.shorter")
        }
    }

    private static func conflictDetailText(for conflict: SnippetStore.TriggerConflict) -> String {
        switch conflict.kind {
        case .emptyTrigger:
            return ""
        case .duplicateTrigger, .caseShadow:
            return conflict.trigger
        case .prefixShadow:
            if let blocked = conflict.blockedTriggerSummary {
                return "\(conflict.trigger) → \(blocked)"
            }
            return conflict.trigger
        }
    }
}

/// One conflicting snippet row inside Snippet Manager's Conflict Resolution Mode.
///
/// Supports inline trigger editing with live `SnippetTriggerAuthoringValidator.conflict`
/// feedback, plus Edit (opens `SnippetEditorSheet`), Disable, and Delete actions backed by
/// lossless `ConflictSnippetActionTarget` occurrence identities.
final class ConflictSnippetItemRowView: NSView, NSTextFieldDelegate {
    let item: ConflictResolverSnapshot.Item
    private let groupsProvider: () -> [SnippetGroup]
    private let onRename: (SnippetStore.TriggerConflictTarget, String) -> Void
    private let onEdit: (ConflictResolverSnapshot.Item) -> Void
    private let onDisable: (SnippetStore.TriggerConflictTarget) -> Void
    private let onDelete: (ConflictResolverSnapshot.Item) -> Void
    private let onInlineFocusChanged: (ActiveInlineConflictEdit?) -> Void
    private let loc = LocalizationManager.shared

    private var actionTargets: [ConflictSnippetActionTarget] = []
    private let triggerField = NSTextField()
    private let validationLabel = DevTypeTheme.makeLabel(
        "",
        font: DevTypeTheme.font(10.5, .medium),
        color: DevTypeTheme.textSecondary
    )
    private let saveTriggerButton: CapsuleButton
    private var isTriggerValid = false

    init(
        item: ConflictResolverSnapshot.Item,
        draftTrigger: String? = nil,
        groupsProvider: @escaping () -> [SnippetGroup],
        onRename: @escaping (SnippetStore.TriggerConflictTarget, String) -> Void,
        onEdit: @escaping (ConflictResolverSnapshot.Item) -> Void,
        onDisable: @escaping (SnippetStore.TriggerConflictTarget) -> Void,
        onDelete: @escaping (ConflictResolverSnapshot.Item) -> Void,
        onInlineFocusChanged: @escaping (ActiveInlineConflictEdit?) -> Void
    ) {
        self.item = item
        self.groupsProvider = groupsProvider
        self.onRename = onRename
        self.onEdit = onEdit
        self.onDisable = onDisable
        self.onDelete = onDelete
        self.onInlineFocusChanged = onInlineFocusChanged
        self.saveTriggerButton = CapsuleButton(
            title: LocalizationManager.shared.s("conflict.action.saveTrigger"),
            style: .primary
        )
        super.init(frame: .zero)

        buildLayout(initialDraft: draftTrigger)
        validateTriggerLive()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func buildLayout(initialDraft: String?) {
        let snippet = item.snippet
        let title = conflictSnippetTitle(snippet, loc: loc)
        let displayedTrigger = snippet.triggerKeyword.isEmpty
            ? loc.s("conflict.resolver.noTrigger")
            : snippet.triggerKeyword

        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 7
        container.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.04).cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = (
            item.isWinner
                ? DevTypeTheme.accent.withAlphaComponent(0.45)
                : NSColor.white.withAlphaComponent(0.09)
        ).cgColor
        container.translatesAutoresizingMaskIntoConstraints = false
        addSubview(container)

        let titleLabel = DevTypeTheme.makeLabel(
            title,
            font: DevTypeTheme.font(12.5, .semibold),
            color: DevTypeTheme.textPrimary
        )
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.toolTip = title
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let groupText = loc.s("conflict.resolver.group", item.groupName)
        let groupLabel = DevTypeTheme.makeLabel(
            groupText,
            font: DevTypeTheme.font(10.5, .medium),
            color: DevTypeTheme.textTertiary
        )
        groupLabel.lineBreakMode = .byTruncatingMiddle
        groupLabel.toolTip = groupText

        let headerViews: [NSView]
        if item.isWinner {
            let winnerBadge = PillBadgeView(
                text: loc.s("conflict.winner.badge"),
                tint: DevTypeTheme.accent,
                showsDot: true
            )
            winnerBadge.setAccessibilityElement(true)
            winnerBadge.setAccessibilityRole(NSAccessibility.Role.staticText)
            winnerBadge.setAccessibilityLabel(loc.s("conflict.resolver.ax.winner"))
            headerViews = [titleLabel, winnerBadge, groupLabel]
        } else {
            headerViews = [titleLabel, groupLabel]
        }

        let headerRow = NSStackView(views: headerViews)
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 8
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        let previewText = snippet.isImageSnippet
            ? loc.s("manager.preview.image")
            : SnippetOneLinePreview.text(snippet.replacementText)
        let previewLabel = DevTypeTheme.makeLabel(
            previewText,
            font: DevTypeTheme.font(10.5),
            color: DevTypeTheme.textSecondary
        )
        previewLabel.lineBreakMode = .byTruncatingTail
        previewLabel.toolTip = snippet.isImageSnippet ? snippet.imagePath : snippet.replacementText
        previewLabel.translatesAutoresizingMaskIntoConstraints = false

        // Inline editable trigger field + live validation + Save
        triggerField.translatesAutoresizingMaskIntoConstraints = false
        triggerField.font = DevTypeTheme.mono(11.5, .bold)
        triggerField.textColor = DevTypeTheme.textPrimary
        triggerField.isEditable = true
        triggerField.isSelectable = true
        triggerField.isBordered = true
        triggerField.bezelStyle = .roundedBezel
        triggerField.controlSize = .small
        triggerField.focusRingType = .default
        triggerField.placeholderString = loc.s("editor.trigger.placeholder")
        triggerField.stringValue = initialDraft ?? snippet.triggerKeyword
        triggerField.delegate = self
        triggerField.setAccessibilityLabel(loc.s("conflict.resolver.ax.triggerField", title))

        saveTriggerButton.controlSize = .small
        saveTriggerButton.translatesAutoresizingMaskIntoConstraints = false
        let saveTarget = ConflictSnippetActionTarget(target: item.target) { [weak self] _ in
            self?.commitInlineRename()
        }
        actionTargets.append(saveTarget)
        saveTriggerButton.target = saveTarget
        saveTriggerButton.action = #selector(ConflictSnippetActionTarget.invoke(_:))
        saveTriggerButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.saveTrigger", title))

        validationLabel.translatesAutoresizingMaskIntoConstraints = false
        validationLabel.lineBreakMode = .byTruncatingTail
        validationLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let editTarget = ConflictSnippetActionTarget(target: item.target) { [onEdit, item] _ in
            onEdit(item)
        }
        actionTargets.append(editTarget)
        let editButton = CapsuleButton(
            title: loc.s("manager.edit"),
            style: .secondary,
            target: editTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        editButton.controlSize = .small
        editButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.edit", title))

        let disableTarget = ConflictSnippetActionTarget(target: item.target, handler: onDisable)
        actionTargets.append(disableTarget)
        let disableButton = CapsuleButton(
            title: loc.s("conflict.action.disable"),
            style: .secondary,
            target: disableTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        disableButton.controlSize = .small
        disableButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.disable", title))

        let deleteTarget = ConflictSnippetActionTarget(target: item.target) { [onDelete, item] _ in
            onDelete(item)
        }
        actionTargets.append(deleteTarget)
        let deleteButton = CapsuleButton(
            title: loc.s("conflict.action.delete"),
            style: .destructive,
            target: deleteTarget,
            action: #selector(ConflictSnippetActionTarget.invoke(_:))
        )
        deleteButton.controlSize = .small
        deleteButton.setAccessibilityLabel(loc.s("conflict.resolver.ax.delete", title))

        let buttonRow = NSStackView(views: [editButton, disableButton, deleteButton])
        buttonRow.orientation = .horizontal
        buttonRow.alignment = .centerY
        buttonRow.spacing = 6
        buttonRow.translatesAutoresizingMaskIntoConstraints = false

        let editorRow = NSStackView(views: [triggerField, saveTriggerButton, validationLabel])
        editorRow.orientation = .horizontal
        editorRow.alignment = .centerY
        editorRow.spacing = 8
        editorRow.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(headerRow)
        container.addSubview(previewLabel)
        container.addSubview(editorRow)
        container.addSubview(buttonRow)

        NSLayoutConstraint.activate([
            container.topAnchor.constraint(equalTo: topAnchor, constant: 3),
            container.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 18),
            container.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            container.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -3),

            headerRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 8),
            headerRow.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 10),
            headerRow.trailingAnchor.constraint(lessThanOrEqualTo: buttonRow.leadingAnchor, constant: -10),

            previewLabel.topAnchor.constraint(equalTo: headerRow.bottomAnchor, constant: 3),
            previewLabel.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            previewLabel.trailingAnchor.constraint(lessThanOrEqualTo: buttonRow.leadingAnchor, constant: -10),

            buttonRow.topAnchor.constraint(equalTo: container.topAnchor, constant: 10),
            buttonRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),

            triggerField.widthAnchor.constraint(equalToConstant: 148),
            editorRow.topAnchor.constraint(equalTo: previewLabel.bottomAnchor, constant: 8),
            editorRow.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor),
            editorRow.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -10),
            editorRow.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor, constant: -8),
        ])

        let baseLabel = loc.s("conflict.resolver.ax.item", title, displayedTrigger, item.groupName)
        let fullLabel = item.isWinner
            ? "\(baseLabel), \(loc.s("conflict.resolver.ax.winner"))"
            : baseLabel
        setAccessibilityElement(true)
        setAccessibilityRole(NSAccessibility.Role.row)
        setAccessibilityLabel(fullLabel)
        setAccessibilityChildren([triggerField, saveTriggerButton, validationLabel, editButton, disableButton, deleteButton])
    }

    func focusTriggerField(draftText: String?, selectedRange: NSRange?) {
        if let draftText {
            triggerField.stringValue = draftText
            validateTriggerLive()
        }
        window?.makeFirstResponder(triggerField)
        if let selectedRange, let editor = triggerField.currentEditor() {
            let maxLocation = (triggerField.stringValue as NSString).length
            let safeLocation = min(selectedRange.location, maxLocation)
            let safeLength = min(selectedRange.length, maxLocation - safeLocation)
            editor.selectedRange = NSRange(location: safeLocation, length: safeLength)
        }
    }

    private func validateTriggerLive() {
        let trimmed = triggerField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let unchanged = trimmed == item.snippet.triggerKeyword

        guard !trimmed.isEmpty else {
            isTriggerValid = false
            saveTriggerButton.isEnabled = false
            let message = loc.s("editor.error.emptyTrigger")
            setValidationStatus(message, isError: true)
            return
        }

        if trimmed.count > AbbreviationMatcher.matchableTriggerLimit {
            isTriggerValid = false
            saveTriggerButton.isEnabled = false
            let message = loc.s("editor.error.tooLong", AbbreviationMatcher.matchableTriggerLimit)
            setValidationStatus(message, isError: true)
            return
        }

        if let conflict = SnippetTriggerAuthoringValidator.conflict(
            trigger: trimmed,
            caseSensitive: item.snippet.isCaseSensitive,
            requireWordBoundary: item.snippet.requireWordBoundary,
            enabled: item.snippet.enabled,
            excludingID: item.snippet.id,
            groups: groupsProvider()
        ) {
            isTriggerValid = false
            saveTriggerButton.isEnabled = false
            let message = Self.conflictMessage(conflict, typedTrigger: trimmed, loc: loc)
            setValidationStatus(message, isError: true)
            return
        }

        isTriggerValid = true
        saveTriggerButton.isEnabled = !unchanged
        if unchanged {
            setValidationStatus("", isError: false)
        } else {
            setValidationStatus("✓ " + loc.s("editor.trigger.available"), isError: false)
        }
    }

    private func setValidationStatus(_ message: String, isError: Bool) {
        validationLabel.stringValue = message
        validationLabel.toolTip = message.isEmpty ? nil : message
        validationLabel.textColor = isError ? DevTypeTheme.statusOrange : DevTypeTheme.statusGreen
        validationLabel.setAccessibilityElement(!message.isEmpty)
        validationLabel.setAccessibilityRole(NSAccessibility.Role.staticText)
        validationLabel.setAccessibilityValue(message)
        if isError && !message.isEmpty {
            validationLabel.setAccessibilityLabel(message)
        }
    }

    private func commitInlineRename() {
        validateTriggerLive()
        let trimmed = triggerField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isTriggerValid, trimmed != item.snippet.triggerKeyword else { return }
        onInlineFocusChanged(nil)
        onRename(item.target, trimmed)
    }

    // MARK: - NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        let range = triggerField.currentEditor()?.selectedRange
        onInlineFocusChanged(ActiveInlineConflictEdit(
            targetKey: item.targetKey,
            draftText: triggerField.stringValue,
            selectedRange: range
        ))
    }

    func controlTextDidChange(_ obj: Notification) {
        validateTriggerLive()
        let range = triggerField.currentEditor()?.selectedRange
        onInlineFocusChanged(ActiveInlineConflictEdit(
            targetKey: item.targetKey,
            draftText: triggerField.stringValue,
            selectedRange: range
        ))
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        onInlineFocusChanged(nil)
    }

    func control(
        _ control: NSControl,
        textView: NSTextView,
        doCommandBy commandSelector: Selector
    ) -> Bool {
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            if saveTriggerButton.isEnabled {
                commitInlineRename()
            } else {
                NSSound.beep()
            }
            return true
        }
        if commandSelector == #selector(NSResponder.cancelOperation(_:)) {
            triggerField.stringValue = item.snippet.triggerKeyword
            validateTriggerLive()
            onInlineFocusChanged(nil)
            window?.makeFirstResponder(superview)
            return true
        }
        return false
    }

    static func conflictMessage(
        _ conflict: SnippetStore.TriggerConflict,
        typedTrigger: String,
        loc: LocalizationManager
    ) -> String {
        switch conflict.kind {
        case .emptyTrigger:
            return loc.s("editor.error.emptyTrigger")
        case .duplicateTrigger:
            return loc.s("editor.error.conflict.duplicate", conflict.trigger)
        case .caseShadow:
            return loc.s("editor.error.conflict.caseShadow", conflict.trigger)
        case .prefixShadow:
            return loc.s(
                "editor.error.conflict.prefixShadow",
                conflict.trigger,
                conflict.blockedTriggerSummary ?? typedTrigger
            )
        }
    }
}

func conflictSnippetTitle(_ snippet: SnippetModel, loc: LocalizationManager) -> String {
    let title = snippet.displayTitle.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty ? loc.s("conflict.resolver.untitled") : title
}
