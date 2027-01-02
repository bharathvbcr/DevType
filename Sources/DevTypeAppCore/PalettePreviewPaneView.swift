import AppKit
import ExpanderEngine

/// Lightweight read-only preview pane displayed beside Inline Search results when toggled (`⌘Y`).
///
/// Renders full multi-line macro output via `MacroPreview.render`, shows trigger and group
/// metadata, loads image snippet previews asynchronously through `SnippetThumbnailCache`, and
/// keeps Keychain-backed secret snippets strictly masked.
final class PalettePreviewPaneView: NSView, ThemeReactive {
    private static let imagePreviewEdge: CGFloat = 160

    let titleLabel = DevTypeTheme.makeLabel("", style: .body, weight: .semibold, color: DevTypeTheme.textPrimary)
    let triggerPill = PillBadgeView(text: "", tint: DevTypeTheme.accent, style: .micro, weight: .bold, family: .monospaced, truncates: true)
    let groupLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
    /// Shown for a snippet scoped away from the frontmost app: the list dims that row and picks it
    /// as a copy, so the pane names why.
    let outOfScopeBadge = PillBadgeView(text: "", tint: DevTypeTheme.statusOrange, style: .micro, weight: .semibold, truncates: true)
    let aliasesLabel = DevTypeTheme.makeLabel(
        "",
        style: .micro,
        weight: .medium,
        family: .monospaced,
        color: DevTypeTheme.textSecondary,
        wrapping: true
    )
    let metadataLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)

    private let headerStack = NSStackView()
    private let metaRow = NSStackView()
    private let bodyDivider = DevTypeTheme.makeHairline()
    let speechControlBar: InlineSpeechControlBar
    let speechSession: InlineSpeechSessionController
    var onKeyLoopNeedsUpdate: (() -> Void)?
    private var bodyTopToDividerConstraint: NSLayoutConstraint?
    private var bodyTopToSpeechBarConstraint: NSLayoutConstraint?
    private var currentSnippet: SnippetModel?

    let bodyScrollView = NSScrollView()
    let bodyTextView = NSTextView()

    private let secretContainer = NSView()
    private let secretIconView = NSImageView()
    let secretMaskLabel = DevTypeTheme.makeLabel("", style: .callout, weight: .semibold, family: .monospaced, color: DevTypeTheme.textPrimary)
    private let secretNoticeLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textSecondary, wrapping: true)

    private let imageContainer = NSView()
    let imagePreviewView = NSImageView()
    private let imageNameLabel = DevTypeTheme.makeLabel("", style: .tiny, weight: .medium, color: DevTypeTheme.textTertiary)
    private var currentImagePath: String = ""

    private let emptyContainer = NSView()
    private let emptyLabel = DevTypeTheme.makeLabel("", style: .caption2, color: DevTypeTheme.textTertiary, wrapping: true)

    /// Current rendered body text shown for text snippets and commands (empty for secrets/images/empty state).
    var displayedBodyText: String { bodyTextView.string }
    /// True when the secret masked placeholder is currently active.
    var isShowingSecretPlaceholder: Bool { !secretContainer.isHidden }
    /// True when the image preview container is currently active.
    var isShowingImagePreview: Bool { !imageContainer.isHidden }
    var isBodyPinnedToSpeechBarForTesting: Bool { bodyTopToSpeechBarConstraint?.isActive == true }
    var isBodyPinnedToDividerForTesting: Bool { bodyTopToDividerConstraint?.isActive == true }

    override convenience init(frame frameRect: NSRect) {
        self.init(frame: frameRect, speechController: .shared)
    }

    init(frame frameRect: NSRect, speechController: VoiceSpeechController) {
        self.speechControlBar = InlineSpeechControlBar(
            compact: true,
            loc: .shared,
            speechController: speechController
        )
        self.speechSession = InlineSpeechSessionController(
            controlBar: self.speechControlBar,
            speechController: speechController
        )
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setupUI()
        speechSession.attachTextView(bodyTextView)
        speechSession.onPlayRequested = { [weak self] in
            _ = self?.startSpeechPlaybackIfEligible()
        }
        speechSession.onVisibilityChanged = { [weak self] barVisible in
            self?.applySpeechBarVisibilityLayout(barVisible: barVisible)
            self?.onKeyLoopNeedsUpdate?()
        }
        speechSession.onPresentationChanged = { [weak self] in
            self?.onKeyLoopNeedsUpdate?()
        }
        updateSpeechBarVisibility(isVisible: false, isPlayable: false)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        bodyTextView.font = snapshot.font(for: .callout)
        bodyTextView.textColor = DevTypeTheme.textPrimary
        let maxPillWidth = snapshot.scaled(110)
        triggerPill.maximumWidth = maxPillWidth
        outOfScopeBadge.maximumWidth = maxPillWidth
        secretIconView.image = DevTypeTheme.tintedSymbol(
            "lock.shield.fill",
            size: snapshot.scaled(22),
            weight: .medium,
            color: DevTypeTheme.accent
        )
        needsLayout = true
    }

    private func setupUI() {
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 2
        titleLabel.cell?.wraps = true
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        triggerPill.maximumWidth = 110
        triggerPill.setContentHuggingPriority(.required, for: .horizontal)
        triggerPill.setContentCompressionResistancePriority(.required, for: .horizontal)

        groupLabel.translatesAutoresizingMaskIntoConstraints = false
        groupLabel.lineBreakMode = .byTruncatingTail
        groupLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        metaRow.orientation = .horizontal
        metaRow.alignment = .centerY
        metaRow.spacing = 6
        metaRow.translatesAutoresizingMaskIntoConstraints = false
        metaRow.addArrangedSubview(triggerPill)
        metaRow.addArrangedSubview(groupLabel)
        outOfScopeBadge.maximumWidth = 110
        outOfScopeBadge.setContentHuggingPriority(.required, for: .horizontal)
        outOfScopeBadge.isHidden = true
        metaRow.addArrangedSubview(outOfScopeBadge)

        aliasesLabel.translatesAutoresizingMaskIntoConstraints = false
        aliasesLabel.lineBreakMode = .byTruncatingTail
        aliasesLabel.maximumNumberOfLines = 2
        aliasesLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        aliasesLabel.isHidden = true

        headerStack.orientation = .vertical
        headerStack.alignment = .leading
        headerStack.spacing = 6
        headerStack.translatesAutoresizingMaskIntoConstraints = false
        headerStack.addArrangedSubview(titleLabel)
        headerStack.addArrangedSubview(metaRow)
        headerStack.addArrangedSubview(aliasesLabel)

        bodyDivider.translatesAutoresizingMaskIntoConstraints = false

        // Read-only multi-line text preview
        bodyScrollView.translatesAutoresizingMaskIntoConstraints = false
        bodyScrollView.hasVerticalScroller = true
        bodyScrollView.autohidesScrollers = true
        bodyScrollView.borderType = .noBorder
        bodyScrollView.drawsBackground = false

        bodyTextView.isEditable = false
        bodyTextView.isSelectable = true
        bodyTextView.isRichText = false
        bodyTextView.drawsBackground = false
        bodyTextView.textContainerInset = NSSize(width: 2, height: 6)
        bodyTextView.dtBindFont(style: .callout)
        bodyTextView.textColor = DevTypeTheme.textPrimary
        bodyTextView.isHorizontallyResizable = false
        bodyTextView.isVerticallyResizable = true
        bodyTextView.autoresizingMask = [.width]
        bodyTextView.textContainer?.widthTracksTextView = true
        bodyTextView.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        bodyScrollView.documentView = bodyTextView

        // Secret masked placeholder
        secretContainer.translatesAutoresizingMaskIntoConstraints = false
        secretContainer.isHidden = true
        secretIconView.translatesAutoresizingMaskIntoConstraints = false
        secretIconView.image = DevTypeTheme.tintedSymbol("lock.shield.fill", size: 22, weight: .medium, color: DevTypeTheme.accent)
        secretIconView.imageScaling = .scaleProportionallyUpOrDown
        secretIconView.dtSetAccessibilityElement(false)
        secretMaskLabel.translatesAutoresizingMaskIntoConstraints = false
        secretMaskLabel.alignment = .center
        secretNoticeLabel.translatesAutoresizingMaskIntoConstraints = false
        secretNoticeLabel.alignment = .center
        secretNoticeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let secretStack = NSStackView(views: [secretIconView, secretMaskLabel, secretNoticeLabel])
        secretStack.orientation = .vertical
        secretStack.alignment = .centerX
        secretStack.spacing = 8
        secretStack.translatesAutoresizingMaskIntoConstraints = false
        secretContainer.addSubview(secretStack)

        // Image preview container
        imageContainer.translatesAutoresizingMaskIntoConstraints = false
        imageContainer.isHidden = true
        imagePreviewView.translatesAutoresizingMaskIntoConstraints = false
        imagePreviewView.imageScaling = .scaleProportionallyDown
        imagePreviewView.wantsLayer = true
        imagePreviewView.layer?.cornerRadius = 8
        imagePreviewView.layer?.masksToBounds = true
        imagePreviewView.dtSetAccessibilityElement(false)
        imageNameLabel.translatesAutoresizingMaskIntoConstraints = false
        imageNameLabel.alignment = .center
        imageNameLabel.lineBreakMode = .byTruncatingMiddle
        imageNameLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let imageStack = NSStackView(views: [imagePreviewView, imageNameLabel])
        imageStack.orientation = .vertical
        imageStack.alignment = .centerX
        imageStack.spacing = 8
        imageStack.translatesAutoresizingMaskIntoConstraints = false
        imageContainer.addSubview(imageStack)

        // Empty state container
        emptyContainer.translatesAutoresizingMaskIntoConstraints = false
        emptyContainer.isHidden = true
        emptyLabel.translatesAutoresizingMaskIntoConstraints = false
        emptyLabel.alignment = .center
        emptyContainer.addSubview(emptyLabel)

        metadataLabel.translatesAutoresizingMaskIntoConstraints = false
        metadataLabel.lineBreakMode = .byTruncatingTail
        metadataLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        metadataLabel.isHidden = true

        addSubview(headerStack)
        addSubview(bodyDivider)
        addSubview(speechControlBar)
        addSubview(bodyScrollView)
        addSubview(secretContainer)
        addSubview(imageContainer)
        addSubview(emptyContainer)
        addSubview(metadataLabel)

        let bodyTopToDivider = bodyScrollView.topAnchor.constraint(equalTo: bodyDivider.bottomAnchor, constant: 6)
        let bodyTopToSpeechBar = bodyScrollView.topAnchor.constraint(equalTo: speechControlBar.bottomAnchor, constant: 6)
        bodyTopToDividerConstraint = bodyTopToDivider
        bodyTopToSpeechBarConstraint = bodyTopToSpeechBar

        NSLayoutConstraint.activate([
            headerStack.topAnchor.constraint(equalTo: topAnchor, constant: 10),
            headerStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            headerStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            titleLabel.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),
            metaRow.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),
            aliasesLabel.widthAnchor.constraint(lessThanOrEqualTo: headerStack.widthAnchor),

            bodyDivider.topAnchor.constraint(equalTo: headerStack.bottomAnchor, constant: 10),
            bodyDivider.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            bodyDivider.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            speechControlBar.topAnchor.constraint(equalTo: bodyDivider.bottomAnchor, constant: 8),
            speechControlBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            speechControlBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),

            bodyTopToDivider,
            bodyScrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            bodyScrollView.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            bodyScrollView.bottomAnchor.constraint(equalTo: metadataLabel.topAnchor, constant: -6),

            secretContainer.topAnchor.constraint(equalTo: bodyDivider.bottomAnchor, constant: 6),
            secretContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            secretContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            secretContainer.bottomAnchor.constraint(equalTo: metadataLabel.topAnchor, constant: -6),

            secretStack.centerXAnchor.constraint(equalTo: secretContainer.centerXAnchor),
            secretStack.centerYAnchor.constraint(equalTo: secretContainer.centerYAnchor),
            secretStack.leadingAnchor.constraint(greaterThanOrEqualTo: secretContainer.leadingAnchor),
            secretStack.trailingAnchor.constraint(lessThanOrEqualTo: secretContainer.trailingAnchor),
            secretIconView.widthAnchor.constraint(equalToConstant: 24),
            secretIconView.heightAnchor.constraint(equalToConstant: 24),

            imageContainer.topAnchor.constraint(equalTo: bodyDivider.bottomAnchor, constant: 6),
            imageContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            imageContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            imageContainer.bottomAnchor.constraint(equalTo: metadataLabel.topAnchor, constant: -6),

            imageStack.centerXAnchor.constraint(equalTo: imageContainer.centerXAnchor),
            imageStack.centerYAnchor.constraint(equalTo: imageContainer.centerYAnchor),
            imageStack.leadingAnchor.constraint(greaterThanOrEqualTo: imageContainer.leadingAnchor),
            imageStack.trailingAnchor.constraint(lessThanOrEqualTo: imageContainer.trailingAnchor),
            imagePreviewView.widthAnchor.constraint(lessThanOrEqualToConstant: Self.imagePreviewEdge),
            imagePreviewView.heightAnchor.constraint(lessThanOrEqualToConstant: Self.imagePreviewEdge),

            emptyContainer.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            emptyContainer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            emptyContainer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            emptyContainer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),

            emptyLabel.centerXAnchor.constraint(equalTo: emptyContainer.centerXAnchor),
            emptyLabel.centerYAnchor.constraint(equalTo: emptyContainer.centerYAnchor),
            emptyLabel.leadingAnchor.constraint(greaterThanOrEqualTo: emptyContainer.leadingAnchor),
            emptyLabel.trailingAnchor.constraint(lessThanOrEqualTo: emptyContainer.trailingAnchor),

            metadataLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14),
            metadataLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
            metadataLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8)
        ])

        setAccessibilityRole(.group)
        let previewLabel = LocalizationManager.shared.s("search.preview.axLabel")
        setAccessibilityLabel(previewLabel)
        bodyTextView.setAccessibilityLabel(previewLabel)
    }

    func configure(for row: PaletteListRow?, loc: LocalizationManager) {
        let previewLabel = loc.s("search.preview.axLabel")
        setAccessibilityLabel(previewLabel)
        bodyTextView.setAccessibilityLabel(previewLabel)
        guard let row else {
            showEmpty(loc: loc)
            return
        }
        switch row {
        case .header:
            showEmpty(loc: loc)
        case .snippet(let hit):
            configureSnippet(hit, loc: loc)
        case .command(let hit):
            configureCommand(hit, loc: loc)
        }
    }

    @discardableResult
    func startSpeechPlaybackIfEligible() -> Bool {
        guard let snippet = currentSnippet,
              !speechControlBar.isHidden else {
            return false
        }
        return speechSession.play(snippet: snippet) != nil
    }

    func stopSpeechPlayback() {
        speechSession.stop()
    }

    private func updateSpeechBarVisibility(isVisible: Bool, isPlayable: Bool) {
        speechSession.setContentEligibility(isVisible: isVisible, isPlayable: isPlayable)
        applySpeechBarVisibilityLayout(barVisible: !speechControlBar.isHidden)
    }

    private func applySpeechBarVisibilityLayout(barVisible: Bool) {
        bodyTopToSpeechBarConstraint?.isActive = barVisible
        bodyTopToDividerConstraint?.isActive = !barVisible
    }

    private func showEmpty(loc: LocalizationManager) {
        currentSnippet = nil
        speechSession.stop()
        updateSpeechBarVisibility(isVisible: false, isPlayable: false)
        currentImagePath = ""
        headerStack.isHidden = true
        bodyDivider.isHidden = true
        bodyScrollView.isHidden = true
        secretContainer.isHidden = true
        imageContainer.isHidden = true
        metadataLabel.isHidden = true
        aliasesLabel.stringValue = ""
        aliasesLabel.isHidden = true
        aliasesLabel.toolTip = nil
        emptyContainer.isHidden = false
        bodyTextView.string = ""
        emptyLabel.stringValue = loc.s("search.preview.empty")
    }

    private func configureSnippet(_ hit: SearchHit, loc: LocalizationManager) {
        let snippet = hit.snippet
        if currentSnippet?.id != snippet.id {
            speechSession.stop()
        }
        emptyContainer.isHidden = true
        headerStack.isHidden = false
        bodyDivider.isHidden = false

        titleLabel.stringValue = snippet.displayTitle
        // Show the primary composed trigger in the pill and list any aliases below, noting a
        // matched alias when the query matched an alias rather than the primary trigger.
        let allTriggers = Self.deduplicatedTriggers(for: hit)
        let primaryTrigger = allTriggers.first ?? (hit.effectiveTrigger.isEmpty ? snippet.triggerKeyword : hit.effectiveTrigger)
        let hasTrigger = !primaryTrigger.isEmpty
        let tint = hasTrigger && snippet.enabled && !hit.isOutOfScope ? DevTypeTheme.accent : DevTypeTheme.statusGray
        let allTriggersText = allTriggers.joined(separator: ", ")
        triggerPill.update(text: hasTrigger ? primaryTrigger : "—", tint: tint)
        triggerPill.toolTip = hasTrigger ? (allTriggersText.isEmpty ? primaryTrigger : allTriggersText) : nil

        let otherTriggers = allTriggers.count > 1 ? Array(allTriggers.dropFirst()) : []
        if hasTrigger, !otherTriggers.isEmpty {
            let matchedAlias = hit.effectiveTrigger != primaryTrigger ? hit.effectiveTrigger : nil
            let formattedAliases = otherTriggers.map { alias in
                if let matchedAlias, alias == matchedAlias {
                    return loc.s("palette.preview.matchedAlias", alias)
                }
                return alias
            }
            aliasesLabel.stringValue = "\(loc.s("ax.editor.aliases")): \(formattedAliases.joined(separator: ", "))"
            aliasesLabel.toolTip = allTriggersText
            aliasesLabel.isHidden = false
        } else {
            aliasesLabel.stringValue = ""
            aliasesLabel.toolTip = nil
            aliasesLabel.isHidden = true
        }

        groupLabel.stringValue = hit.groupName
        groupLabel.toolTip = hit.groupName
        outOfScopeBadge.isHidden = !hit.isOutOfScope
        if hit.isOutOfScope {
            outOfScopeBadge.update(text: loc.s("palette.section.otherApps"), tint: DevTypeTheme.statusOrange)
        }

        let cleanedTags = snippet.tags
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !cleanedTags.isEmpty {
            metadataLabel.stringValue = cleanedTags.prefix(4).map { "#\($0)" }.joined(separator: " ")
            metadataLabel.isHidden = false
        } else {
            metadataLabel.stringValue = ""
            metadataLabel.isHidden = true
        }

        if snippet.isSecret {
            currentSnippet = nil
            currentImagePath = ""
            bodyScrollView.isHidden = true
            imageContainer.isHidden = true
            secretContainer.isHidden = false
            bodyTextView.string = ""
            secretMaskLabel.stringValue = snippet.maskedReplacement
            secretNoticeLabel.stringValue = loc.s("search.preview.secretNotice")
            updateSpeechBarVisibility(isVisible: false, isPlayable: false)
        } else if snippet.isImageSnippet {
            currentSnippet = nil
            bodyScrollView.isHidden = true
            secretContainer.isHidden = true
            imageContainer.isHidden = false
            bodyTextView.string = ""
            loadImagePreview(for: snippet.imagePath, in: snippet.mountOrigin?.imagesDirectory)
            updateSpeechBarVisibility(isVisible: false, isPlayable: false)
        } else {
            currentImagePath = ""
            secretContainer.isHidden = true
            imageContainer.isHidden = true
            bodyScrollView.isHidden = false
            let rendered = MacroPreview.render(snippet.replacementText)
            if bodyTextView.string != rendered {
                speechSession.clearHighlight()
                bodyTextView.string = rendered
                bodyTextView.scrollToBeginningOfDocument(nil)
            }
            let canSpeak = !snippet.isAITransformSnippet
                && !rendered.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            currentSnippet = canSpeak ? snippet : nil
            updateSpeechBarVisibility(isVisible: canSpeak, isPlayable: canSpeak)
        }
    }

    private func configureCommand(_ hit: PaletteCommandHit, loc: LocalizationManager) {
        currentSnippet = nil
        speechSession.stop()
        updateSpeechBarVisibility(isVisible: false, isPlayable: false)
        currentImagePath = ""
        emptyContainer.isHidden = true
        headerStack.isHidden = false
        bodyDivider.isHidden = false
        secretContainer.isHidden = true
        imageContainer.isHidden = true
        bodyScrollView.isHidden = false
        metadataLabel.stringValue = ""
        metadataLabel.isHidden = true
        aliasesLabel.stringValue = ""
        aliasesLabel.toolTip = nil
        aliasesLabel.isHidden = true
        outOfScopeBadge.isHidden = true

        titleLabel.stringValue = loc.s(hit.command.titleKey)
        let triggerText = hit.command.trigger.isEmpty ? "·" : hit.command.trigger
        let tint = hit.isEnabled ? DevTypeTheme.accent : DevTypeTheme.textTertiary
        triggerPill.update(text: triggerText, tint: tint)
        triggerPill.toolTip = hit.command.trigger.isEmpty ? nil : hit.command.trigger
        groupLabel.stringValue = loc.s(hit.command.section.titleKey)

        if let reason = hit.disabledReason, !reason.isEmpty {
            bodyTextView.string = reason
        } else if !hit.insertText.isEmpty && hit.insertText != hit.preview {
            bodyTextView.string = "\(hit.preview)\n\n\(hit.insertText)"
        } else {
            bodyTextView.string = hit.preview
        }
        bodyTextView.scrollToBeginningOfDocument(nil)
    }

    private static func deduplicatedTriggers(for hit: SearchHit) -> [String] {
        let fallback = hit.effectiveTrigger.isEmpty ? hit.snippet.triggerKeyword : hit.effectiveTrigger
        guard !fallback.isEmpty else { return [] }
        guard !hit.snippet.isSecret, hit.snippet.isLiteralTrigger else {
            return [fallback]
        }
        var result: [String] = []
        var seen: Set<String> = []
        let candidates = hit.effectiveTriggers.isEmpty ? [fallback] : hit.effectiveTriggers
        for trigger in candidates {
            let trimmed = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        let trimmedMatched = hit.effectiveTrigger.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedMatched.isEmpty, seen.insert(trimmedMatched).inserted {
            result.append(trimmedMatched)
        }
        return result
    }

    private func loadImagePreview(for path: String, in directory: URL? = nil) {
        currentImagePath = path
        imageNameLabel.stringValue = (path as NSString).lastPathComponent
        if let cached = SnippetThumbnailCache.shared.thumbnail(
            for: path,
            in: directory,
            edge: Self.imagePreviewEdge,
            completion: { [weak self] image in
                guard let self, self.currentImagePath == path else { return }
                self.imagePreviewView.image = image
            }
        ) {
            imagePreviewView.image = cached
        } else {
            imagePreviewView.image = DevTypeTheme.symbol(
                "photo",
                size: 32,
                weight: .regular,
                color: DevTypeTheme.textTertiary
            )
        }
    }
}
