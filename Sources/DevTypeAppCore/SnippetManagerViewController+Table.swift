import AppKit
import Carbon.HIToolbox
import ExpanderEngine

enum ReorderDirection {
    case up
    case down
}

/// One snippet row: enable switch, pin button, title + preview + tags, trigger pill, usage count.
final class SnippetRowView: NSView {
    /// Longest trigger the pill may show before it truncates. Past this the row's
    /// title and preview would be starved of space.
    private static let maxPillWidth: CGFloat = 150
    private static let maxCompactAliasedPillWidth: CGFloat = 116
    private static let maxVisibleTags = 3

    let enableSwitch = NSSwitch()
    let pinButton = NSButton()
    private let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    private let previewLabel = MarqueeLabel(style: .caption2, color: DevTypeTheme.textSecondary)
    private let tagsStack = NSStackView()
    let triggerPill = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .caption2, weight: .bold, family: .monospaced, truncates: true)
    let aliasBadge = PillBadgeView(text: "", tint: DevTypeTheme.textSecondary, style: .micro, weight: .semibold, family: .monospaced, truncates: false)
    private let usageLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, family: .monospaced, color: DevTypeTheme.textTertiary)
    private let textStack = NSStackView()
    private let metricsStack = NSStackView()
    /// Thumbnail for image snippets. Zero-width for every other kind, so text rows are laid out
    /// exactly as before.
    private let thumbnail = NSImageView()
    private var thumbnailWidth: NSLayoutConstraint?
    /// Image path this cell is currently showing, so an async decode landing after the cell has
    /// been recycled for a different snippet is discarded instead of drawn on the wrong row.
    private var thumbnailPath: String = ""

    /// Kept on the row rather than read from the label, so a `configure` that
    /// recycles the cell under a stationary pointer resumes the scroll instead of
    /// waiting for the next mouse move.
    private var isHovered = false
    private var hoverTracking: NSTrackingArea?
    private var rowCustomActions: [NSAccessibilityCustomAction] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        enableSwitch.translatesAutoresizingMaskIntoConstraints = false
        enableSwitch.controlSize = .small

        pinButton.translatesAutoresizingMaskIntoConstraints = false
        pinButton.isBordered = false
        pinButton.title = ""
        pinButton.imagePosition = .imageOnly
        pinButton.imageScaling = .scaleProportionallyDown
        pinButton.setContentHuggingPriority(.required, for: .horizontal)
        pinButton.setContentCompressionResistancePriority(.required, for: .horizontal)

        titleLabel.lineBreakMode = .byTruncatingTail
        usageLabel.alignment = .right
        triggerPill.maximumWidth = Self.maxPillWidth

        // The title and preview are the only elastic things in the row: they give
        // way first when a long replacement needs more room than there is.
        // (`MarqueeLabel` sets its own compression resistance in `init`.)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        tagsStack.orientation = .horizontal
        tagsStack.alignment = .centerY
        tagsStack.spacing = 4
        tagsStack.translatesAutoresizingMaskIntoConstraints = false
        tagsStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        tagsStack.isHidden = true

        textStack.orientation = .vertical
        textStack.alignment = .leading
        textStack.spacing = 1
        textStack.translatesAutoresizingMaskIntoConstraints = false
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        textStack.addArrangedSubview(titleLabel)
        textStack.addArrangedSubview(previewLabel)
        textStack.addArrangedSubview(tagsStack)

        // Trailing metrics live in a stack so the usage counter can be *removed*
        // from layout when it is zero. The old fixed 24pt reservation meant the
        // trigger pills of counted and uncounted rows never lined up.
        metricsStack.orientation = .horizontal
        metricsStack.alignment = .centerY
        metricsStack.spacing = 8
        metricsStack.translatesAutoresizingMaskIntoConstraints = false
        metricsStack.setContentCompressionResistancePriority(.defaultHigh + 1, for: .horizontal)
        metricsStack.setContentHuggingPriority(.defaultHigh + 1, for: .horizontal)
        // Now that the text column claims the rest of the row, the metrics have
        // to stay welded to their own content width. `setContentHuggingPriority`
        // is not enough — a stack view arranges by its *own* hugging priority,
        // and under the default `.gravityAreas` it happily stretched across the
        // row and flung the usage count away from its pill.
        metricsStack.distribution = .fill
        metricsStack.setHuggingPriority(.required, for: .horizontal)
        usageLabel.setContentHuggingPriority(.required, for: .horizontal)
        usageLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        aliasBadge.setContentHuggingPriority(.required, for: .horizontal)
        aliasBadge.setContentCompressionResistancePriority(.required, for: .horizontal)
        aliasBadge.isHidden = true
        metricsStack.addArrangedSubview(triggerPill)
        metricsStack.addArrangedSubview(aliasBadge)
        metricsStack.addArrangedSubview(usageLabel)
        metricsStack.setCustomSpacing(4, after: triggerPill)

        let separator = HairlineView(axis: .horizontal, color: { DevTypeTheme.rowSeparator })

        thumbnail.translatesAutoresizingMaskIntoConstraints = false
        thumbnail.imageScaling = .scaleProportionallyDown
        thumbnail.wantsLayer = true
        thumbnail.layer?.cornerRadius = 4
        thumbnail.layer?.masksToBounds = true
        thumbnail.dtSetAccessibilityElement(false)
        addSubview(thumbnail)
        addSubview(enableSwitch)
        addSubview(pinButton)
        addSubview(textStack)
        addSubview(metricsStack)
        addSubview(separator)

        // The 1pt separator sits on the bottom edge, so everything centres against
        // a half-point-shifted axis to stay optically centred inside the row.
        let centreOffset: CGFloat = -0.5
        NSLayoutConstraint.activate([
            enableSwitch.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            enableSwitch.centerYAnchor.constraint(equalTo: centerYAnchor, constant: centreOffset),

            pinButton.leadingAnchor.constraint(equalTo: enableSwitch.trailingAnchor, constant: 6),
            pinButton.centerYAnchor.constraint(equalTo: centerYAnchor, constant: centreOffset),
            pinButton.widthAnchor.constraint(equalToConstant: 20),
            pinButton.heightAnchor.constraint(equalToConstant: 20),

            // Both labels span the whole text column, and the column spans the
            // whole row. As a `<=`, the stack settled at whatever its widest
            // label measured — so a preview one point past its own measured
            // width truncated ("El Paso" → "El P…") with hundreds of points of
            // empty row to its right, and a recycled cell inherited the previous
            // occupant's narrower width. The trigger pill still takes the space
            // it needs: it outranks the text on hugging and compression alike.
            titleLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),
            previewLabel.widthAnchor.constraint(equalTo: textStack.widthAnchor),

            thumbnail.leadingAnchor.constraint(equalTo: pinButton.trailingAnchor, constant: 8),
            thumbnail.centerYAnchor.constraint(equalTo: centerYAnchor, constant: centreOffset),
            thumbnail.heightAnchor.constraint(lessThanOrEqualToConstant: SnippetThumbnailCache.thumbnailEdge),

            textStack.leadingAnchor.constraint(equalTo: thumbnail.trailingAnchor, constant: 0),
            textStack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: centreOffset),
            textStack.trailingAnchor.constraint(equalTo: metricsStack.leadingAnchor, constant: -12),

            metricsStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            metricsStack.centerYAnchor.constraint(equalTo: centerYAnchor, constant: centreOffset),

            separator.leadingAnchor.constraint(equalTo: pinButton.trailingAnchor, constant: 8),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])

        // Collapsed by default; `configure` widens it only for image snippets.
        let width = thumbnail.widthAnchor.constraint(equalToConstant: 0)
        width.isActive = true
        thumbnailWidth = width
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: Hover
    //
    // A truncated replacement scrolls only while the pointer is on its row, so
    // the list stays still until you actually go looking at one.

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTracking { removeTrackingArea(hoverTracking) }
        // `.inVisibleRect` keeps the area correct as the table scrolls and as the
        // cell is recycled at a different size, without recomputing the rect.
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        super.mouseEntered(with: event)
        isHovered = true
        previewLabel.isScrolling = true
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        isHovered = false
        previewLabel.isScrolling = false
    }

    /// Shows a cached thumbnail for image snippets and collapses to nothing for every other
    /// kind, so text rows keep their previous layout exactly.
    ///
    /// Decoding happens off the main thread. The completion checks `thumbnailPath` before
    /// drawing: a recycled cell that has moved on to a different snippet must not have the
    /// previous row's image land on it.
    private func configureThumbnail(for snippet: SnippetModel, isCompact: Bool) {
        guard snippet.isImageSnippet, !isCompact else {
            thumbnailPath = ""
            thumbnail.image = nil
            thumbnail.isHidden = true
            thumbnailWidth?.constant = 0
            return
        }
        let edge = SnippetThumbnailCache.thumbnailEdge
        thumbnailPath = snippet.imagePath
        thumbnail.isHidden = false
        // Reserve the space before the image arrives so the row does not reflow under the user.
        thumbnailWidth?.constant = edge + 10

        let path = snippet.imagePath
        if let cached = SnippetThumbnailCache.shared.thumbnail(
            for: path,
            in: snippet.mountOrigin?.imagesDirectory,
            edge: edge,
            completion: { [weak self] image in
                guard let self, self.thumbnailPath == path else { return }
                self.thumbnail.image = image
            }
        ) {
            thumbnail.image = cached
        } else {
            // Placeholder until the decode lands — and the permanent state for an image whose
            // file has gone missing, which reads as "this is an image snippet, and it is broken".
            thumbnail.image = DevTypeTheme.symbol(
                "photo",
                size: 16,
                weight: .regular,
                color: DevTypeTheme.textTertiary
            )
        }
    }

    private func configureTags(for snippet: SnippetModel, isCompact: Bool) {
        for subview in tagsStack.arrangedSubviews {
            tagsStack.removeArrangedSubview(subview)
            subview.removeFromSuperview()
        }
        let cleaned = snippet.tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !isCompact, !cleaned.isEmpty else {
            tagsStack.isHidden = true
            return
        }
        tagsStack.isHidden = false
        let visible = cleaned.prefix(Self.maxVisibleTags)
        let overflowCount = cleaned.count - visible.count
        for tag in visible {
            let pill = PillBadgeView(
                text: "#\(tag)",
                tint: DevTypeTheme.textSecondary,
                style: .micro,
                weight: .medium,
                truncates: true
            )
            pill.maximumWidth = 68
            pill.dtSetAccessibilityElement(false)
            tagsStack.addArrangedSubview(pill)
        }
        if overflowCount > 0 {
            let overflowPill = PillBadgeView(
                text: "+\(overflowCount)",
                tint: DevTypeTheme.textTertiary,
                style: .micro,
                weight: .semibold,
                truncates: false
            )
            overflowPill.dtSetAccessibilityElement(false)
            tagsStack.addArrangedSubview(overflowPill)
        }
    }

    /// §4.5: `usageCount` is passed in rather than read from `snippet.usageCount`
    /// — usage now lives in a coalesced sidecar and the model field is legacy.
    ///
    /// No row here is ever a secret: the manager's `groups` come from
    /// `SnippetStore.loadSnippetGroups()`, which lifts every secret out into the independent
    /// `secrets` collection the Secrets manager owns. There is nothing to mask.
    func configure(
        with snippet: SnippetModel,
        effectiveTrigger: String? = nil,
        effectiveAliases: [String] = [],
        usageCount: Int,
        isCompact: Bool = false,
        customActions: [AccessibleActionRowView.RowAction] = []
    ) {
        let loc = LocalizationManager.shared
        enableSwitch.state = snippet.enabled ? .on : .off
        pinButton.image = DevTypeTheme.tintedSymbol(
            snippet.isPinned ? "pin.fill" : "pin",
            size: 11,
            weight: snippet.isPinned ? .semibold : .regular,
            color: snippet.isPinned ? DevTypeTheme.accent : DevTypeTheme.textTertiary
        )
        pinButton.toolTip = loc.s(snippet.isPinned ? "manager.snippet.unpin" : "manager.snippet.pin")
        pinButton.dtSetAccessibilityElement(true)
        pinButton.setAccessibilityRole(.button)
        pinButton.setAccessibilityLabel(
            loc.s(snippet.isPinned ? "ax.snippetRow.unpin" : "ax.snippetRow.pin", snippet.displayTitle)
        )
        pinButton.setAccessibilityValue(loc.s(snippet.isPinned ? "ax.pinned" : "ax.notPinned"))

        titleLabel.stringValue = snippet.displayTitle
        titleLabel.textColor = snippet.enabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        if let themedTitle = titleLabel as? ThemedLabel {
            themedTitle.setTextStyle(isCompact ? .footnote : .body, weight: .semibold)
        } else {
            titleLabel.dtBindFont(style: isCompact ? .footnote : .body, weight: .semibold)
        }
        configureThumbnail(for: snippet, isCompact: isCompact)
        configureTags(for: snippet, isCompact: isCompact)

        // The filename is the least informative thing about an image, and the thumbnail beside
        // it now carries the identity. Say what the row *is*, and leave the path to the tooltip
        // and the editor.
        previewLabel.stringValue = snippet.isImageSnippet
            ? loc.s("manager.preview.image")
            : SnippetOneLinePreview.text(snippet.replacementText)
        previewLabel.textColor = snippet.enabled ? DevTypeTheme.textSecondary : DevTypeTheme.textTertiary
        previewLabel.isHidden = isCompact
        // Recycled cells inherit whatever the pointer is doing to *this* row now,
        // not what it was doing to the snippet that used to live here.
        previewLabel.isScrolling = isHovered && !isCompact

        // A replacement long enough to truncate is the common case for address,
        // degree, and paragraph snippets — surface the whole thing on hover
        // instead of making the user open the editor to read it.
        toolTip = snippet.isImageSnippet ? snippet.imagePath : snippet.replacementText

        // An empty trigger used to render as "·", which the pill drew as a lone
        // dot in a circle and read as a rendering glitch. An em dash in the muted
        // tint reads as "nothing set here", which is what it means.
        let displayTrigger = effectiveTrigger ?? snippet.triggerKeyword
        let hasTrigger = !displayTrigger.isEmpty
        let rawAliases: [String]
        if !effectiveAliases.isEmpty {
            rawAliases = effectiveAliases
        } else if effectiveTrigger == nil {
            rawAliases = Array(snippet.allTriggers.dropFirst())
        } else {
            rawAliases = []
        }

        var seenTriggers: Set<String> = []
        var allTriggers: [String] = []
        if hasTrigger {
            seenTriggers.insert(displayTrigger)
            allTriggers.append(displayTrigger)
        }
        var uniqueAliases: [String] = []
        if hasTrigger, !snippet.isSecret, snippet.isLiteralTrigger {
            for alias in rawAliases {
                let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, seenTriggers.insert(trimmed).inserted else { continue }
                uniqueAliases.append(trimmed)
                allTriggers.append(trimmed)
            }
        }

        let allTriggersText = allTriggers.joined(separator: ", ")
        triggerPill.maximumWidth = isCompact && !uniqueAliases.isEmpty
            ? Self.maxCompactAliasedPillWidth
            : Self.maxPillWidth
        triggerPill.update(
            text: hasTrigger ? displayTrigger : "—",
            tint: hasTrigger && snippet.enabled ? DevTypeTheme.accent : DevTypeTheme.statusGray
        )
        triggerPill.toolTip = hasTrigger ? allTriggersText : loc.s("ax.noTrigger")

        if uniqueAliases.isEmpty {
            aliasBadge.isHidden = true
            aliasBadge.toolTip = nil
        } else {
            aliasBadge.update(
                text: "+\(uniqueAliases.count)",
                tint: snippet.enabled ? DevTypeTheme.textSecondary : DevTypeTheme.statusGray
            )
            aliasBadge.isHidden = false
            aliasBadge.toolTip = allTriggersText
        }

        usageLabel.stringValue = usageCount > 0 ? "×\(usageCount)" : ""
        usageLabel.isHidden = usageCount == 0
        usageLabel.toolTip = usageCount > 0 ? loc.s("ax.snippetRow.help", usageCount) : nil

        // §5.1: the NSSwitch had no label at all, so VoiceOver said "switch, on"
        // with no indication of *which* snippet it toggles. The row itself was
        // four unlabeled text fields in a plain NSView.
        let spokenTrigger = hasTrigger
            ? allTriggersText
            : loc.s("ax.noTrigger")
        enableSwitch.setAccessibilityLabel(loc.s("ax.snippetRow.toggle", snippet.displayTitle))
        enableSwitch.setAccessibilityValue(loc.s(snippet.enabled ? "ax.enabled" : "ax.disabled"))
        dtApplyRowAccessibility(
            RowAccessibilityDescriptor(
                role: .row,
                label: loc.s("ax.snippetRow", snippet.displayTitle, spokenTrigger),
                // §5.2: enabled/disabled is spoken, not conveyed by dimming alone.
                value: loc.s(snippet.enabled ? "ax.enabled" : "ax.disabled"),
                help: loc.s("ax.snippetRow.help", usageCount),
                // The switch and pin toggle stay elements in their own right so VO can activate them.
                interactiveChildren: [enableSwitch, pinButton]
            )
        )
        rowCustomActions = customActions
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { action in
                NSAccessibilityCustomAction(name: action.title) {
                    action.handler()
                }
            }
        setAccessibilityCustomActions(rowCustomActions.isEmpty ? nil : rowCustomActions)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        rowCustomActions.isEmpty ? nil : rowCustomActions
    }
}

// MARK: - Sidebar row

/// Source-list style group row: tinted icon chip (custom symbol + group color),
/// name, and snippet count. Disabled groups render dimmed.
final class GroupRowView: NSView {
    private let iconChip = NSView()
    private let iconView = NSImageView()
    private let nameLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .medium, color: DevTypeTheme.textPrimary)
    private let statusBadgeView = NSImageView()
    private let countLabel = DevTypeTheme.makeLabel("", style: .micro, weight: .semibold, color: DevTypeTheme.textTertiary)
    private var statusBadgeWidthConstraint: NSLayoutConstraint?
    private var rowCustomActions: [NSAccessibilityCustomAction] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        iconChip.wantsLayer = true
        iconChip.translatesAutoresizingMaskIntoConstraints = false
        iconChip.layer?.cornerRadius = 6
        iconChip.layer?.borderWidth = 1

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        nameLabel.lineBreakMode = .byTruncatingTail
        nameLabel.translatesAutoresizingMaskIntoConstraints = false
        statusBadgeView.translatesAutoresizingMaskIntoConstraints = false
        statusBadgeView.imageScaling = .scaleProportionallyUpOrDown
        statusBadgeView.isHidden = true
        countLabel.translatesAutoresizingMaskIntoConstraints = false

        iconChip.addSubview(iconView)
        addSubview(iconChip)
        addSubview(nameLabel)
        addSubview(statusBadgeView)
        addSubview(countLabel)

        let badgeWidth = statusBadgeView.widthAnchor.constraint(equalToConstant: 0)
        statusBadgeWidthConstraint = badgeWidth

        NSLayoutConstraint.activate([
            iconChip.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconChip.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconChip.widthAnchor.constraint(equalToConstant: 22),
            iconChip.heightAnchor.constraint(equalToConstant: 22),

            iconView.centerXAnchor.constraint(equalTo: iconChip.centerXAnchor),
            iconView.centerYAnchor.constraint(equalTo: iconChip.centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            nameLabel.leadingAnchor.constraint(equalTo: iconChip.trailingAnchor, constant: 8),
            nameLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            nameLabel.trailingAnchor.constraint(lessThanOrEqualTo: statusBadgeView.leadingAnchor, constant: -4),

            statusBadgeView.trailingAnchor.constraint(equalTo: countLabel.leadingAnchor, constant: -4),
            statusBadgeView.centerYAnchor.constraint(equalTo: centerYAnchor),
            badgeWidth,
            statusBadgeView.heightAnchor.constraint(equalToConstant: 12),

            countLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            countLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var currentChipTint: NSColor = DevTypeTheme.accent

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyChipAppearance()
    }

    private func applyChipAppearance() {
        // swiftlint:disable no_raw_layer_cgcolor
        dtPerformWithEffectiveAppearance {
            iconChip.layer?.backgroundColor = currentChipTint.withAlphaComponent(0.14).cgColor
            iconChip.layer?.borderColor = currentChipTint.withAlphaComponent(0.32).cgColor
        }
        // swiftlint:enable no_raw_layer_cgcolor
    }

    func configure(
        symbol: String,
        name: String,
        count: Int?,
        tint: NSColor,
        enabled: Bool,
        badgeSymbol: String? = nil,
        badgeTint: NSColor = DevTypeTheme.textTertiary,
        badgeToolTip: String? = nil,
        accessibilityDescriptor: RowAccessibilityDescriptor,
        customActions: [AccessibleActionRowView.RowAction] = []
    ) {
        let effective = enabled ? tint : DevTypeTheme.textTertiary
        currentChipTint = effective
        applyChipAppearance()
        iconView.image = DevTypeTheme.tintedSymbol(symbol, size: 11, weight: .semibold, color: effective)
        nameLabel.stringValue = name
        nameLabel.textColor = enabled ? DevTypeTheme.textPrimary : DevTypeTheme.textTertiary
        countLabel.stringValue = count.map { "\($0)" } ?? ""
        if let badgeSymbol {
            statusBadgeView.image = DevTypeTheme.tintedSymbol(badgeSymbol, size: 10, weight: .semibold, color: badgeTint)
            statusBadgeView.toolTip = badgeToolTip
            statusBadgeView.isHidden = false
            statusBadgeWidthConstraint?.constant = 12
        } else {
            statusBadgeView.image = nil
            statusBadgeView.toolTip = nil
            statusBadgeView.isHidden = true
            statusBadgeWidthConstraint?.constant = 0
        }
        toolTip = badgeToolTip
        // §5.2: dimming to 0.72 alpha plus a colour shift was the *only* signal
        // that a group was disabled. Keep the visual, add a strikethrough so the
        // difference survives greyscale, and speak it over AX below.
        alphaValue = enabled ? 1.0 : 0.72
        if enabled {
            nameLabel.stringValue = name
        } else {
            nameLabel.attributedStringValue = NSAttributedString(
                string: name,
                attributes: [
                    .font: nameLabel.font ?? DevTypeTheme.font(.callout, .medium),
                    .foregroundColor: DevTypeTheme.textTertiary,
                    .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                    .strikethroughColor: DevTypeTheme.textTertiary
                ]
            )
        }

        // §5.1: one labelled element instead of two anonymous text fields.
        dtApplyRowAccessibility(accessibilityDescriptor)
        rowCustomActions = customActions
            .filter { !$0.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { action in
                NSAccessibilityCustomAction(name: action.title) {
                    action.handler()
                }
            }
        setAccessibilityCustomActions(rowCustomActions.isEmpty ? nil : rowCustomActions)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        rowCustomActions.isEmpty ? nil : rowCustomActions
    }
}
private final class SidebarSectionHeaderView: NSView {
    private let titleLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .bold, color: DevTypeTheme.textTertiary)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor)
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func configure(title: String) {
        titleLabel.stringValue = title.uppercased()
        titleLabel.dtSetAccessibilityElement(false)
        dtApplyAccessibility(
            role: NSAccessibility.Role.group,
            label: title
        )
    }
}

extension SnippetManagerViewController {
    // MARK: - Outline (Smart Views, Nested Groups, Tags)

    var primaryRootGroups: [SnippetGroup] {
        groupTree.rootGroups().filter { !$0.isMounted }
    }

    var mountedRootGroups: [SnippetGroup] {
        groupTree.rootGroups().filter(\.isMounted)
    }

    var unavailableMountStates: [MountedLibraryState] {
        (library.mountCoordinator?.mountStates() ?? []).filter { $0.record.isEnabled && !$0.status.isHealthy }
    }

    var visibleSidebarSections: [SnippetManagerSidebarSection] {
        var sections: [SnippetManagerSidebarSection] = [.smartViews, .groups]
        if !mountedRootGroups.isEmpty || !unavailableMountStates.isEmpty {
            sections.append(.mountedFolders)
        }
        if !sidebarTags.isEmpty {
            sections.append(.tags)
        }
        return sections
    }

    func sidebarNode(for key: SidebarNodeKey) -> SidebarNode {
        if let existing = sidebarNodes[key] { return existing }
        let created = SidebarNode(key: key)
        sidebarNodes[key] = created
        return created
    }

    func selectSidebarRow(for selection: SnippetManagerSidebarSelection) {
        switch selection {
        case .allSnippets, .pinned:
            groupOutline.expandItem(sidebarNode(for: .section(.smartViews)))
        case .group(let id):
            let section: SnippetManagerSidebarSection = groupTree.group(for: id)?.isMounted == true
                ? .mountedFolders
                : .groups
            groupOutline.expandItem(sidebarNode(for: .section(section)))
            for ancestorID in groupTree.ancestorIDs(of: id).reversed() {
                groupOutline.expandItem(sidebarNode(for: .group(ancestorID)))
            }
        case .tag:
            if visibleSidebarSections.contains(.tags) {
                groupOutline.expandItem(sidebarNode(for: .section(.tags)))
            }
        }
        let targetNode = sidebarNode(for: SidebarNodeKey.from(selection))
        let row = groupOutline.row(forItem: targetNode)
        if row >= 0 {
            groupOutline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        guard let node = item as? SidebarNode else {
            return visibleSidebarSections.count
        }
        switch node.key {
        case .section(.smartViews):
            return 2
        case .section(.groups):
            return primaryRootGroups.count
        case .section(.mountedFolders):
            return mountedRootGroups.count + unavailableMountStates.count
        case .section(.tags):
            return sidebarTags.count
        case .group(let id):
            return groupTree.children(of: id).count
        case .allSnippets, .pinned, .unavailableMount, .tag:
            return 0
        }
    }

    func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        guard let node = item as? SidebarNode else {
            return sidebarNode(for: .section(visibleSidebarSections[index]))
        }
        switch node.key {
        case .section(.smartViews):
            return sidebarNode(for: index == 0 ? .allSnippets : .pinned)
        case .section(.groups):
            let root = primaryRootGroups[index]
            return sidebarNode(for: .group(root.id))
        case .section(.mountedFolders):
            let mountedRoots = mountedRootGroups
            if index < mountedRoots.count {
                return sidebarNode(for: .group(mountedRoots[index].id))
            }
            let unavailable = unavailableMountStates[index - mountedRoots.count]
            return sidebarNode(for: .unavailableMount(unavailable.record.id))
        case .section(.tags):
            return sidebarNode(for: .tag(sidebarTags[index].name))
        case .group(let id):
            let child = groupTree.children(of: id)[index]
            return sidebarNode(for: .group(child.id))
        case .allSnippets, .pinned, .unavailableMount, .tag:
            return sidebarNode(for: .allSnippets)
        }
    }

    func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.key {
        case .section(.smartViews):
            return true
        case .section(.groups):
            return !primaryRootGroups.isEmpty
        case .section(.mountedFolders):
            return !mountedRootGroups.isEmpty || !unavailableMountStates.isEmpty
        case .section(.tags):
            return !sidebarTags.isEmpty
        case .group(let id):
            return groupTree.hasChildren(id)
        case .allSnippets, .pinned, .unavailableMount, .tag:
            return false
        }
    }

    func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        switch node.key {
        case .section, .unavailableMount:
            return false
        case .allSnippets, .pinned, .group, .tag:
            return true
        }
    }

    func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
        guard let node = item as? SidebarNode else { return nil }
        if case .section(let section) = node.key {
            let headerID = NSUserInterfaceItemIdentifier("sidebarSectionHeader")
            let header: SidebarSectionHeaderView
            if let reused = outlineView.makeView(withIdentifier: headerID, owner: self) as? SidebarSectionHeaderView {
                header = reused
            } else {
                header = SidebarSectionHeaderView()
                header.identifier = headerID
            }
            header.configure(title: loc.s(section.localizationKey))
            return header
        }

        let identifier = NSUserInterfaceItemIdentifier("groupRow")
        let row: GroupRowView
        if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? GroupRowView {
            row = reused
        } else {
            row = GroupRowView()
            row.identifier = identifier
        }
        switch node.key {
        case .section:
            break
        case .allSnippets:
            let allTitle = loc.s("manager.group.all")
            // Summed rather than flattened: this runs per outline row render, and the
            // flattened array was allocated and discarded to produce one integer.
            let allCount = groups.reduce(0) { $0 + $1.snippets.count }
            row.configure(
                symbol: "square.stack.3d.up.fill",
                name: allTitle,
                count: allCount,
                tint: DevTypeTheme.accent,
                enabled: true,
                accessibilityDescriptor: SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
                    for: .allSnippets(name: allTitle, count: allCount),
                    localization: loc
                )
            )
        case .pinned:
            let pinnedTitle = loc.s("manager.sidebar.pinned")
            let pinnedCount = groups.reduce(0) { partial, group in
                partial + group.snippets.reduce(0) { $0 + ($1.isPinned ? 1 : 0) }
            }
            row.configure(
                symbol: "pin.fill",
                name: pinnedTitle,
                count: pinnedCount,
                tint: DevTypeTheme.accent,
                enabled: true,
                accessibilityDescriptor: SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
                    for: .pinned(name: pinnedTitle, count: pinnedCount),
                    localization: loc
                )
            )
        case .group(let id):
            if let group = groupTree.group(for: id) {
                let subtreeCount = groupTree.totalSnippetCount(inSubtreeOf: group.id)
                let badgeSymbol: String? = group.isReadOnly ? "lock.fill" : nil
                let badgeToolTip: String? = group.isReadOnly
                    ? loc.s("mount.badge.readOnly.tooltip", group.mountDisplayName ?? group.name)
                    : nil
                row.configure(
                    symbol: group.symbol,
                    name: group.name,
                    count: subtreeCount,
                    tint: DevTypeTheme.tint(forGroupColorHex: group.colorHex),
                    enabled: group.enabled,
                    badgeSymbol: badgeSymbol,
                    badgeTint: DevTypeTheme.textTertiary,
                    badgeToolTip: badgeToolTip,
                    accessibilityDescriptor: SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
                        for: .group(name: group.name, count: subtreeCount, enabled: group.enabled),
                        localization: loc
                    ),
                    customActions: groupAccessibilityCustomActions(for: group.id)
                )
            }
        case .unavailableMount(let mountID):
            if let state = unavailableMountStates.first(where: { $0.record.id == mountID }) {
                let detail = state.status.statusDetail ?? loc.s("mount.status.offline")
                row.configure(
                    symbol: "folder.badge.questionmark",
                    name: state.record.displayName,
                    count: nil,
                    tint: DevTypeTheme.statusOrange,
                    enabled: false,
                    badgeSymbol: "exclamationmark.triangle.fill",
                    badgeTint: DevTypeTheme.statusOrange,
                    badgeToolTip: detail,
                    accessibilityDescriptor: RowAccessibilityDescriptor(
                        role: .row,
                        label: state.record.displayName,
                        value: detail
                    )
                )
            }
        case .tag(let name):
            let tagCount = sidebarTags.first {
                $0.name.caseInsensitiveCompare(name) == .orderedSame
            }?.count ?? 0
            row.configure(
                symbol: "tag.fill",
                name: "#\(name)",
                count: tagCount,
                tint: DevTypeTheme.textSecondary,
                enabled: true,
                accessibilityDescriptor: SnippetManagerAccessibilityCoordinator.SidebarRowSemantics.descriptor(
                    for: .tag(name: name, count: tagCount),
                    localization: loc
                )
            )
        }
        return row
    }

    func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
        let rowView = RoundedSelectionRowView.dequeue(from: outlineView, owner: self)
        rowView.selectionRadius = 7
        rowView.selectionInset = NSEdgeInsets(top: 1, left: 6, bottom: 1, right: 6)
        return rowView
    }

    func outlineViewSelectionDidChange(_ notification: Notification) {
        let row = groupOutline.selectedRow
        guard row >= 0 else { return }
        hasResolvedInitialGroupSelection = true
        // `reloadGroups` set `sidebarSelection` to match and re-filters the table itself, with
        // the mutation clamp; re-filtering here first would lose the selection it clamps.
        guard !isSyncingGroupOutline else { return }
        pendingMutationSelectionClamp = false
        guard let node = groupOutline.item(atRow: row) as? SidebarNode,
              let nextSelection = node.key.selection else {
            return
        }
        guard nextSelection != sidebarSelection else { return }
        let previousSelection = lastCommittedSidebarSelection
        guardInspectorDraftBeforeProceeding(
            onProceed: { [weak self] in
                guard let self else { return }
                self.sidebarSelection = nextSelection
                self.lastCommittedSidebarSelection = nextSelection
                self.applyFilterAndReloadTable()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.isSyncingGroupOutline = true
                self.selectSidebarRow(for: previousSelection)
                self.isSyncingGroupOutline = false
            }
        )
    }

    // MARK: Group drag-to-reparent / reorder & snippet drop onto sidebar

    func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
        guard let node = item as? SidebarNode,
              case .group(let groupID) = node.key,
              groupTree.group(for: groupID)?.isMounted != true else { return nil }
        return SnippetManagerDragPayload.makeGroupItem(id: groupID)
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        let pasteboard = info.draggingPasteboard
        let snippetIDs = SnippetManagerDragPayload.snippetIDs(from: pasteboard)
        if !snippetIDs.isEmpty {
            guard let node = item as? SidebarNode else { return [] }
            switch node.key {
            case .group(let targetID):
                guard groupTree.group(for: targetID)?.isReadOnly != true else { return [] }
                if index != NSOutlineViewDropOnItemIndex {
                    outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
                }
                return .move
            case .pinned, .tag:
                if index != NSOutlineViewDropOnItemIndex {
                    outlineView.setDropItem(item, dropChildIndex: NSOutlineViewDropOnItemIndex)
                }
                return .copy
            case .section, .allSnippets, .unavailableMount:
                return []
            }
        }

        if let draggedGroupID = SnippetManagerDragPayload.groupID(from: pasteboard) {
            guard let node = item as? SidebarNode else { return [] }
            switch node.key {
            case .section(.groups):
                guard index >= 0,
                      groupTree.canReparent(groupID: draggedGroupID, toParent: nil) else { return [] }
                return .move
            case .group(let targetGroupID):
                guard groupTree.group(for: targetGroupID)?.isMounted != true,
                      groupTree.canReparent(groupID: draggedGroupID, toParent: targetGroupID) else { return [] }
                return .move
            case .section, .allSnippets, .pinned, .unavailableMount, .tag:
                return []
            }
        }

        return []
    }

    func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        guard let node = item as? SidebarNode else { return false }
        let pasteboard = info.draggingPasteboard

        let snippetIDs = SnippetManagerDragPayload.snippetIDs(from: pasteboard)
        if !snippetIDs.isEmpty {
            let draggedSet = Set(snippetIDs)
            switch node.key {
            case .group(let destID):
                mutate(loc.s("manager.bulk.moveToGroup")) { groups in
                    guard let destGI = groups.firstIndex(where: { $0.id == destID }) else { return }
                    var moved: [SnippetModel] = []
                    for gi in groups.indices {
                        if groups[gi].id == destID { continue }
                        moved.append(contentsOf: groups[gi].snippets.filter { draggedSet.contains($0.id) })
                        groups[gi].snippets.removeAll { draggedSet.contains($0.id) }
                    }
                    groups[destGI].snippets.append(contentsOf: moved)
                }
                return true
            case .pinned:
                mutate(loc.s("manager.bulk.pin")) { groups in
                    for gi in groups.indices {
                        for si in groups[gi].snippets.indices where draggedSet.contains(groups[gi].snippets[si].id) {
                            groups[gi].snippets[si].isPinned = true
                        }
                    }
                }
                return true
            case .tag(let tagName):
                mutate(loc.s("manager.bulk.manageTags")) { groups in
                    for gi in groups.indices {
                        for si in groups[gi].snippets.indices where draggedSet.contains(groups[gi].snippets[si].id) {
                            groups[gi].snippets[si].tags = BulkTagEditPlan.apply(
                                to: groups[gi].snippets[si].tags,
                                add: [tagName],
                                remove: []
                            )
                        }
                    }
                }
                return true
            case .section, .allSnippets, .unavailableMount:
                return false
            }
        }

        guard let draggedID = SnippetManagerDragPayload.groupID(from: pasteboard) else { return false }
        let targetParentID: UUID?
        switch node.key {
        case .section(.groups):
            targetParentID = nil
        case .group(let targetID):
            guard groupTree.group(for: targetID)?.isMounted != true else { return false }
            targetParentID = targetID
        case .section, .allSnippets, .pinned, .unavailableMount, .tag:
            return false
        }

        return moveGroup(
            draggedID,
            toParent: targetParentID,
            childIndex: index,
            preserveOutlineFocus: false
        )
    }

    // MARK: - Shared Group & Snippet Reorder / Reparent Helpers

    var isOutlineViewFocused: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === groupOutline || responder.isDescendant(of: groupOutline)
    }

    var isSnippetTableFocused: Bool {
        guard let responder = view.window?.firstResponder as? NSView else { return false }
        return responder === tableView || responder.isDescendant(of: tableView)
    }

    func canMoveGroup(_ groupID: UUID, direction: ReorderDirection) -> Bool {
        guard groupTree.group(for: groupID) != nil else { return false }
        let parentID = groupTree.effectiveParentID(for: groupID)
        let siblings = groupTree.children(of: parentID)
        guard let currentIndex = siblings.firstIndex(where: { $0.id == groupID }) else { return false }
        switch direction {
        case .up:
            return currentIndex > 0
        case .down:
            return currentIndex < siblings.count - 1
        }
    }

    func canPromoteGroupToTopLevel(_ groupID: UUID) -> Bool {
        groupTree.effectiveParentID(for: groupID) != nil
            && groupTree.canReparent(groupID: groupID, toParent: nil)
    }

    @discardableResult
    func moveSelectedGroup(
        direction: ReorderDirection,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        let row = groupOutline.selectedRow
        guard row >= 0,
              let node = groupOutline.item(atRow: row) as? SidebarNode,
              case .group(let groupID) = node.key else { return false }
        return moveGroup(
            groupID,
            direction: direction,
            preserveOutlineFocus: true,
            completion: completion
        )
    }

    @discardableResult
    func moveGroup(
        _ groupID: UUID,
        direction: ReorderDirection,
        preserveOutlineFocus: Bool = true,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        guard groupTree.group(for: groupID) != nil else { return false }
        let parentID = groupTree.effectiveParentID(for: groupID)
        let siblings = groupTree.children(of: parentID)
        guard let currentIndex = siblings.firstIndex(where: { $0.id == groupID }) else { return false }
        let targetIndex: Int
        switch direction {
        case .up:
            guard currentIndex > 0 else { return false }
            targetIndex = currentIndex - 1
        case .down:
            guard currentIndex < siblings.count - 1 else { return false }
            targetIndex = currentIndex + 1
        }
        return moveGroup(
            groupID,
            toParent: parentID,
            childIndex: targetIndex,
            preserveOutlineFocus: preserveOutlineFocus,
            completion: completion
        )
    }

    @discardableResult
    func moveGroup(
        _ groupID: UUID,
        toParent targetParentID: UUID?,
        childIndex: Int = -1,
        preserveOutlineFocus: Bool = false,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        guard let movingGroup = groupTree.group(for: groupID) else { return false }
        let currentParentID = groupTree.effectiveParentID(for: groupID)

        if targetParentID == currentParentID && childIndex < 0 {
            return false
        }

        guard groupTree.canReparent(groupID: groupID, toParent: targetParentID) else {
            let message = loc.s(
                "manager.group.reparent.invalidDepth.message",
                SnippetGroupTree.maxNestingDepth
            )
            accessibilityCoordinator.announceValidationError(message)
            DevTypeAlert.warn(
                title: loc.s("manager.group.reparent.invalidDepth.title"),
                message: message,
                window: view.window
            )
            return false
        }

        // Validate that reparenting does not push any descendant snippet's composed effective
        // trigger past `AbbreviationMatcher.matchableTriggerLimit` (64 characters).
        var simulatedGroups = groups
        if SnippetGroupTree.reparenting(groupID, toParent: targetParentID, in: &simulatedGroups) {
            let simulatedTree = SnippetGroupTree(groups: simulatedGroups)
            let oversized = simulatedTree.triggersExceedingMatchableLimit(inSubtreeOf: groupID)
            if let first = oversized.first {
                let message = loc.s(
                    "manager.group.reparent.tooLong.message",
                    first.effectiveTrigger,
                    AbbreviationMatcher.matchableTriggerLimit
                )
                accessibilityCoordinator.announceValidationError(message)
                DevTypeAlert.warn(
                    title: loc.s("manager.group.reparent.tooLong.title"),
                    message: message,
                    window: view.window
                )
                return false
            }
        }

        let announcementMessage: String
        if targetParentID == currentParentID {
            let siblingCount = groupTree.children(of: currentParentID).count
            let targetPosition = childIndex >= 0
                ? max(1, min(childIndex + 1, siblingCount))
                : siblingCount
            announcementMessage = loc.s(
                "ax.announce.manager.groupMovedPosition",
                movingGroup.name,
                targetPosition,
                siblingCount
            )
        } else if let targetParentID, let parentName = groupTree.group(for: targetParentID)?.name {
            announcementMessage = loc.s(
                "ax.announce.manager.groupMovedToParent",
                movingGroup.name,
                parentName
            )
        } else {
            announcementMessage = loc.s(
                "ax.announce.manager.groupPromotedToTopLevel",
                movingGroup.name
            )
        }

        mutateValidated(
            loc.s("manager.undo.reorderGroups"),
            announcementKind: .custom(message: announcementMessage),
            onCommit: {
                self.sidebarSelection = .group(groupID)
            },
            afterReload: { [weak self] in
                guard let self else { return }
                self.isSyncingGroupOutline = true
                self.selectSidebarRow(for: .group(groupID))
                self.isSyncingGroupOutline = false
                let row = self.groupOutline.selectedRow
                if row >= 0 {
                    self.groupOutline.scrollRowToVisible(row)
                }
                if preserveOutlineFocus {
                    self.view.window?.makeFirstResponder(self.groupOutline)
                }
            },
            completion: completion,
            { groups in
                let tree = SnippetGroupTree(groups: groups)
                guard tree.canReparent(groupID: groupID, toParent: targetParentID),
                      let sourceIndex = groups.firstIndex(where: { $0.id == groupID }) else {
                    return false
                }
                let previousSiblingOrder = tree.children(of: targetParentID).map(\.id)
                let previousParent = tree.effectiveParentID(for: groupID)

                var movedGroup = groups.remove(at: sourceIndex)
                movedGroup.parentID = targetParentID

                if childIndex >= 0 {
                    let remainingSiblings = SnippetGroupTree(groups: groups).children(of: targetParentID)
                    if childIndex < remainingSiblings.count,
                       let anchorIndex = groups.firstIndex(where: { $0.id == remainingSiblings[childIndex].id }) {
                        groups.insert(movedGroup, at: anchorIndex)
                    } else if let lastSibling = remainingSiblings.last,
                              let lastIndex = groups.firstIndex(where: { $0.id == lastSibling.id }) {
                        groups.insert(movedGroup, at: lastIndex + 1)
                    } else if let parentID = targetParentID,
                              let parentIndex = groups.firstIndex(where: { $0.id == parentID }) {
                        groups.insert(movedGroup, at: parentIndex + 1)
                    } else {
                        groups.append(movedGroup)
                    }
                } else {
                    groups.append(movedGroup)
                }
                let updatedTree = SnippetGroupTree(groups: groups)
                guard updatedTree.triggersExceedingMatchableLimit(inSubtreeOf: groupID).isEmpty else {
                    return false
                }
                if previousParent == targetParentID,
                   updatedTree.children(of: targetParentID).map(\.id) == previousSiblingOrder {
                    return false
                }
                return true
            }
        )
        return true
    }

    private func groupAccessibilityCustomActions(for groupID: UUID) -> [AccessibleActionRowView.RowAction] {
        var actions: [AccessibleActionRowView.RowAction] = []
        if canMoveGroup(groupID, direction: .up) {
            actions.append(
                AccessibleActionRowView.RowAction(title: loc.s("ax.action.moveUp")) { [weak self] in
                    self?.moveGroup(groupID, direction: .up, preserveOutlineFocus: true) ?? false
                }
            )
        }
        if canMoveGroup(groupID, direction: .down) {
            actions.append(
                AccessibleActionRowView.RowAction(title: loc.s("ax.action.moveDown")) { [weak self] in
                    self?.moveGroup(groupID, direction: .down, preserveOutlineFocus: true) ?? false
                }
            )
        }
        if canPromoteGroupToTopLevel(groupID) {
            actions.append(
                AccessibleActionRowView.RowAction(title: loc.s("ax.action.promoteToTopLevel")) { [weak self] in
                    self?.moveGroup(groupID, toParent: nil, preserveOutlineFocus: true) ?? false
                }
            )
        }
        return actions
    }

    // MARK: - §4.6 Snippet drag (to sidebar from any view; intra-table reorder only when eligible)

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
        guard snippets.indices.contains(row) else { return nil }
        return SnippetManagerDragPayload.makeSnippetItem(id: snippets[row].id)
    }

    func tableView(
        _ tableView: NSTableView,
        validateDrop info: NSDraggingInfo,
        proposedRow row: Int,
        proposedDropOperation dropOperation: NSTableView.DropOperation
    ) -> NSDragOperation {
        guard canReorderSnippets,
              dropOperation == .above,
              !SnippetManagerDragPayload.snippetIDs(from: info.draggingPasteboard).isEmpty else { return [] }
        return .move
    }

    func tableView(
        _ tableView: NSTableView,
        acceptDrop info: NSDraggingInfo,
        row: Int,
        dropOperation: NSTableView.DropOperation
    ) -> Bool {
        let draggedIDs = SnippetManagerDragPayload.snippetIDs(from: info.draggingPasteboard)
        return reorderSnippets(
            withIDs: draggedIDs,
            toRow: row,
            preserveTableFocus: false
        )
    }

    func canMoveSnippets(at selectedRows: IndexSet, direction: ReorderDirection) -> Bool {
        guard canReorderSnippets,
              !selectedRows.isEmpty,
              snippets.count > 1,
              selectedRows.allSatisfy({ snippets.indices.contains($0) }) else {
            return false
        }
        switch direction {
        case .up:
            return (selectedRows.first ?? 0) > 0
        case .down:
            return (selectedRows.last ?? snippets.count) < snippets.count - 1
        }
    }

    @discardableResult
    func moveSelectedSnippets(
        direction: ReorderDirection,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        flushPendingFilter()
        let selectedRows = tableView.selectedRowIndexes
        guard canMoveSnippets(at: selectedRows, direction: direction),
              let firstRow = selectedRows.first,
              let lastRow = selectedRows.last else {
            return false
        }
        let selectedIDs = selectedRows.compactMap { snippets.indices.contains($0) ? snippets[$0].id : nil }
        let destinationRow: Int
        switch direction {
        case .up:
            destinationRow = firstRow - 1
        case .down:
            destinationRow = lastRow + 2
        }
        return reorderSnippets(
            withIDs: selectedIDs,
            toRow: destinationRow,
            preserveTableFocus: true,
            completion: completion
        )
    }

    @discardableResult
    func moveSnippet(
        withID snippetID: UUID,
        direction: ReorderDirection,
        preserveTableFocus: Bool = true,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        flushPendingFilter()
        guard let row = snippets.firstIndex(where: { $0.id == snippetID }) else { return false }
        let rowSet = IndexSet(integer: row)
        guard canMoveSnippets(at: rowSet, direction: direction) else { return false }
        let destinationRow = direction == .up ? row - 1 : row + 2
        return reorderSnippets(
            withIDs: [snippetID],
            toRow: destinationRow,
            preserveTableFocus: preserveTableFocus,
            completion: completion
        )
    }

    @discardableResult
    func reorderSnippets(
        withIDs snippetIDs: [UUID],
        toRow destinationRow: Int,
        preserveTableFocus: Bool = false,
        completion: ((SnippetStore.GroupMutationResult) -> Void)? = nil
    ) -> Bool {
        guard canReorderSnippets,
              !snippetIDs.isEmpty,
              let groupID = selectedGroupID else { return false }
        let draggedSet = Set(snippetIDs)
        let movedSnippets = snippets.filter { draggedSet.contains($0.id) }
        guard !movedSnippets.isEmpty else { return false }

        let clampedRow = max(0, min(destinationRow, snippets.count))
        let removedBefore = snippets.prefix(clampedRow)
            .filter { draggedSet.contains($0.id) }
            .count
        let remainingCount = snippets.count - movedSnippets.count
        let destinationIndex = max(0, min(clampedRow - removedBefore, remainingCount))
        let newPosition = destinationIndex + 1

        let announcementMessage: String
        if movedSnippets.count == 1 {
            announcementMessage = loc.s(
                "ax.announce.manager.snippetMoved",
                movedSnippets[0].displayTitle,
                newPosition,
                snippets.count
            )
        } else {
            announcementMessage = loc.s(
                "ax.announce.manager.snippetsMoved",
                movedSnippets.count,
                newPosition,
                snippets.count
            )
        }

        mutateValidated(
            loc.s("manager.undo.reorder"),
            announcementKind: .custom(message: announcementMessage),
            afterReload: { [weak self] in
                guard let self else { return }
                let rows = IndexSet(self.snippets.indices.filter { draggedSet.contains(self.snippets[$0].id) })
                if !rows.isEmpty {
                    self.isRestoringSelectionForInspectorGuard = true
                    self.tableView.selectRowIndexes(rows, byExtendingSelection: false)
                    self.isRestoringSelectionForInspectorGuard = false
                    self.lastCommittedTableSelection = rows
                    if let firstRow = rows.first {
                        self.tableView.scrollRowToVisible(firstRow)
                    }
                    self.updateBulkBar()
                }
                if preserveTableFocus {
                    self.view.window?.makeFirstResponder(self.tableView)
                }
            },
            completion: completion,
            { groups in
                guard let gi = groups.firstIndex(where: { $0.id == groupID }) else { return false }
                let existing = groups[gi].snippets
                let moved = existing.filter { draggedSet.contains($0.id) }
                guard !moved.isEmpty else { return false }
                let removedBeforeDestination = existing.prefix(min(max(0, destinationRow), existing.count))
                    .filter { draggedSet.contains($0.id) }
                    .count
                var remaining = existing.filter { !draggedSet.contains($0.id) }
                let destination = max(0, min(destinationRow - removedBeforeDestination, remaining.count))
                remaining.insert(contentsOf: moved, at: destination)
                guard remaining.map(\.id) != existing.map(\.id) else { return false }
                groups[gi].snippets = remaining
                return true
            }
        )
        return true
    }

    private func snippetAccessibilityCustomActions(
        for snippet: SnippetModel,
        at row: Int
    ) -> [AccessibleActionRowView.RowAction] {
        guard canReorderSnippets, snippets.count > 1 else { return [] }
        var actions: [AccessibleActionRowView.RowAction] = []
        if row > 0 {
            actions.append(
                AccessibleActionRowView.RowAction(title: loc.s("ax.action.moveUp")) { [weak self] in
                    self?.moveSnippet(withID: snippet.id, direction: .up, preserveTableFocus: true) ?? false
                }
            )
        }
        if row < snippets.count - 1 {
            actions.append(
                AccessibleActionRowView.RowAction(title: loc.s("ax.action.moveDown")) { [weak self] in
                    self?.moveSnippet(withID: snippet.id, direction: .down, preserveTableFocus: true) ?? false
                }
            )
        }
        return actions
    }

    /// Reordering only makes sense when the visible list *is* the stored order:
    /// one concrete leaf group, no filter, manual sort.
    var canReorderSnippets: Bool {
        let isLeafGroup: Bool
        if let groupID = selectedGroupID {
            isLeafGroup = !groupTree.hasChildren(groupID)
        } else {
            isLeafGroup = false
        }
        return SnippetReorderEligibility.isAllowed(
            sortMode: sortMode,
            hasConcreteGroup: isLeafGroup,
            filterText: filterField.stringValue,
            filter: activeFilter
        )
    }

    // MARK: - Table

    func numberOfRows(in tableView: NSTableView) -> Int { snippets.count }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row >= 0 && row < snippets.count else { return nil }
        let identifier = NSUserInterfaceItemIdentifier("snippetRow")
        let cell: SnippetRowView
        if let reused = tableView.makeView(withIdentifier: identifier, owner: self) as? SnippetRowView {
            cell = reused
        } else {
            cell = SnippetRowView()
            cell.identifier = identifier
            cell.enableSwitch.target = self
            cell.enableSwitch.action = #selector(toggleSnippetEnabled(_:))
            cell.pinButton.target = self
            cell.pinButton.action = #selector(toggleSnippetPinned(_:))
        }
        cell.enableSwitch.tag = row
        cell.pinButton.tag = row
        // §4.5: usage read from the store, not the legacy model field.
        let snippet = snippets[row]
        let resolvedTriggers: [String]
        let effectiveTrigger: String
        if let groupID = groupTree.groupID(forSnippetID: snippet.id) {
            resolvedTriggers = groupTree.effectiveTriggers(for: snippet, in: groupID)
            effectiveTrigger = resolvedTriggers.first ?? groupTree.effectiveTrigger(for: snippet, in: groupID)
        } else {
            resolvedTriggers = snippet.allTriggers
            effectiveTrigger = snippet.triggerKeyword
        }
        let effectiveAliases = resolvedTriggers.count > 1 ? Array(resolvedTriggers.dropFirst()) : []
        cell.configure(
            with: snippet,
            effectiveTrigger: effectiveTrigger,
            effectiveAliases: effectiveAliases,
            usageCount: library.usageCount(for: snippet),
            isCompact: isCompactDensity,
            customActions: snippetAccessibilityCustomActions(for: snippet, at: row)
        )
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        RoundedSelectionRowView.dequeue(from: tableView, owner: self)
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !isRestoringSelectionForInspectorGuard else { return }
        let nextSelection = tableView.selectedRowIndexes
        let selectedSingleID: UUID? = {
            guard nextSelection.count == 1,
                  let row = nextSelection.first,
                  snippets.indices.contains(row) else { return nil }
            return snippets[row].id
        }()

        let previousSelection = lastCommittedTableSelection
        guardInspectorDraftBeforeProceeding(
            skipIfInspectingSnippetID: selectedSingleID,
            onProceed: { [weak self] in
                guard let self else { return }
                self.lastCommittedTableSelection = nextSelection
                self.updateBulkBar()
                self.syncInspectorToSelection(reconcilingExternalReload: false)
                self.rebuildKeyViewLoop()
            },
            onCancel: { [weak self] in
                guard let self else { return }
                self.isRestoringSelectionForInspectorGuard = true
                self.tableView.selectRowIndexes(previousSelection, byExtendingSelection: false)
                self.isRestoringSelectionForInspectorGuard = false
                self.updateBulkBar()
            }
        )
    }

    @objc private func toggleSnippetEnabled(_ sender: NSSwitch) {
        let row = sender.tag
        guard row >= 0 && row < snippets.count else { return }
        let id = snippets[row].id
        let isOn = sender.state == .on
        mutate(loc.s("manager.undo.toggle")) { groups in
            for gi in groups.indices {
                if let si = groups[gi].snippets.firstIndex(where: { $0.id == id }) {
                    groups[gi].snippets[si].enabled = isOn
                    break
                }
            }
        }
    }

    @objc private func toggleSnippetPinned(_ sender: NSButton) {
        let row = sender.tag
        guard row >= 0 && row < snippets.count else { return }
        let id = snippets[row].id
        let nextPinned = !snippets[row].isPinned
        mutate(loc.s(nextPinned ? "manager.undo.pin" : "manager.undo.unpin")) { groups in
            for gi in groups.indices {
                if let si = groups[gi].snippets.firstIndex(where: { $0.id == id }) {
                    groups[gi].snippets[si].isPinned = nextPinned
                    break
                }
            }
        }
    }
}
