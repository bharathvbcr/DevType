import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {

    // MARK: - WYSIWYG Rich Text (RTFD) composer

    var isRichTextMode: Bool {
        richTextChip?.isOn ?? false
    }

    /// True when editing an existing RTFD snippet whose package failed to load.
    /// Locks body edits and formatting/insertion controls so typed text is never silently discarded on save.
    var isRTFDBodyLocked: Bool {
        isRichTextMode && rtfdLoadFailed
    }

    var isStashedRichTextDiverged: Bool {
        guard let fallback = stashedRichTextPlainFallback else { return false }
        return replacementView.string != fallback
    }

    struct RichTextActiveTraits: Equatable {
        var isBold: Bool = false
        var isItalic: Bool = false
        var isUnderlined: Bool = false
    }

    /// Slim Rich Text formatting toolbar revealed inside `editorContainer` while `Rich Text` is on.
    func makeRichTextToolbar() -> ComposerToolbarView {
        let bar = ComposerToolbarView(accessibilityLabel: loc.s("ax.editor.richtext.toolbar"))
        bar.isHidden = true

        let styleControl = DevTypeTheme.makeSegmentedControl(style: .caption2, weight: .semibold)
        styleControl.translatesAutoresizingMaskIntoConstraints = false
        styleControl.segmentCount = RichTextStyleSegment.allCases.count
        styleControl.trackingMode = .selectAny
        styleControl.segmentStyle = .rounded
        styleControl.controlSize = .small
        styleControl.target = self
        styleControl.action = #selector(richTextStyleSegmentChanged(_:))
        styleControl.setContentHuggingPriority(.required, for: .horizontal)
        styleControl.setContentCompressionResistancePriority(.required, for: .horizontal)
        styleControl.setAccessibilityLabel(loc.s("ax.editor.richtext.styleGroup"))
        for segment in RichTextStyleSegment.allCases {
            let label = loc.s(segment.localizationKey)
            styleControl.setToolTip(label, forSegment: segment.rawValue)
            styleControl.setImageScaling(.scaleProportionallyDown, forSegment: segment.rawValue)
        }
        richTextStyleControl = styleControl
        updateRichTextStyleControlSymbols(for: ThemeEngine.shared.snapshot)

        let smallerBtn = ComposerToolbarButton(
            symbol: "textformat.size.smaller",
            title: loc.s("editor.richtext.smaller"),
            target: self,
            action: #selector(applyRichTextSmallerFont(_:))
        )
        let largerBtn = ComposerToolbarButton(
            symbol: "textformat.size.larger",
            title: loc.s("editor.richtext.larger"),
            target: self,
            action: #selector(applyRichTextLargerFont(_:))
        )
        let colorBtn = ComposerToolbarButton(
            symbol: "paintpalette",
            title: loc.s("editor.richtext.color"),
            target: self,
            action: #selector(showRichTextColorPanel(_:))
        )
        let imageBtn = ComposerToolbarButton(
            symbol: "photo.badge.plus",
            title: loc.s("editor.richtext.insertImage"),
            target: self,
            action: #selector(insertRichTextInlineImage(_:))
        )

        richTextFormatButtons = [
            smallerBtn, largerBtn, colorBtn, imageBtn
        ]
        let formatStack = NSStackView(views: [styleControl] + richTextFormatButtons)
        formatStack.orientation = .horizontal
        formatStack.alignment = .centerY
        formatStack.spacing = 4
        formatStack.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(formatStack)
        NSLayoutConstraint.activate([
            formatStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            formatStack.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -8),
            formatStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    /// Inline notice inside `editorContainer` shown while outside Rich Text mode with a stashed snapshot.
    func makeRichTextBanner() -> ThemedSurfaceView {
        let banner = ThemedSurfaceView(
            background: { DevTypeTheme.accent.withAlphaComponent(0.08) },
            border: nil,
            borderWidth: 0,
            cornerRadius: 0,
            observesDisplayOptions: true
        )
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.isHidden = true

        let iconView = NSImageView()
        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.imageScaling = .scaleProportionallyUpOrDown
        iconView.dtSetAccessibilityElement(false)
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        iconView.setContentCompressionResistancePriority(.required, for: .horizontal)
        richTextBannerIconView = iconView

        let label = DevTypeTheme.makeLabel(
            "",
            style: .micro,
            weight: .medium,
            color: DevTypeTheme.textSecondary,
            wrapping: true
        )
        label.translatesAutoresizingMaskIntoConstraints = false
        label.maximumNumberOfLines = 2
        label.lineBreakMode = .byWordWrapping
        label.cell?.wraps = true
        label.cell?.isScrollable = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        label.setAccessibilityRole(NSAccessibility.Role.staticText)
        richTextBannerLabel = label

        let stack = NSStackView(views: [iconView, label])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(stack)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),

            stack.leadingAnchor.constraint(equalTo: banner.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: banner.trailingAnchor, constant: -8),
            stack.centerYAnchor.constraint(equalTo: banner.centerYAnchor)
        ])
        return banner
    }

    func stashRichTextSessionSnapshotIfNeeded() {
        guard !rtfdLoadFailed else { return }
        let snapshot = currentRTFDDocumentSnapshot()
        guard snapshot.length > 0 else { return }
        stashedRichTextSnapshot = snapshot
        stashedRichTextPlainFallback = RTFDRichTextCompiler.plainTextFallback(from: snapshot)
    }

    func restoreStashedRichTextSnapshot() {
        guard isRichTextMode, let stashed = stashedRichTextSnapshot else { return }
        replacementView.textStorage?.setAttributedString(stashed)
        lastTextLength = (replacementView.string as NSString).length
        clearRichTextSessionSnapshot()
        syncRichTextToolbarSelection()
        refreshPreview()
    }

    func clearRichTextSessionSnapshot() {
        stashedRichTextSnapshot = nil
        stashedRichTextPlainFallback = nil
        updateRichTextBannerUI()
    }

    func promptForDivergedRichTextRestore() {
        DevTypeAlert.present(
            title: loc.s("editor.richtext.restoreStashed.title"),
            message: loc.s("editor.richtext.restoreStashed.message"),
            style: .warning,
            buttons: [
                loc.s("editor.richtext.restoreStashed.restore"),
                loc.s("editor.richtext.restoreStashed.keepEdited"),
                loc.s("common.cancel")
            ],
            window: view.window
        ) { [weak self] index in
            guard let self else { return }
            switch index {
            case 0:
                self.richTextChip.isOn = true
                self.plainChip.isOn = false
                self.didConfirmRTFDFormatConversion = false
                self.updateRichTextModeUI()
                self.restoreStashedRichTextSnapshot()
                self.updateComposerModeUI()
                self.updateMarkdownBarVisibility()
                self.refreshPreview()
                self.rebuildKeyViewLoop()
            case 1:
                self.richTextChip.isOn = true
                self.plainChip.isOn = false
                self.didConfirmRTFDFormatConversion = false
                self.clearRichTextSessionSnapshot()
                self.updateRichTextModeUI()
                self.updateComposerModeUI()
                self.updateMarkdownBarVisibility()
                self.refreshPreview()
                self.rebuildKeyViewLoop()
            default:
                break
            }
        }
    }

    func updateRichTextStyleControlSymbols(for snapshot: ThemeSnapshot) {
        guard let styleControl = richTextStyleControl else { return }
        let pointSize = snapshot.scaled(11.5)
        let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
        let segmentWidth = max(24, snapshot.scaled(24))
        let axChildren = styleControl.accessibilityChildren() as? [NSAccessibilityElement]
        for segment in RichTextStyleSegment.allCases {
            let label = loc.s(segment.localizationKey)
            if let image = NSImage(
                systemSymbolName: segment.symbolName,
                accessibilityDescription: label
            )?.withSymbolConfiguration(config) {
                image.isTemplate = true
                styleControl.setImage(image, forSegment: segment.rawValue)
            }
            styleControl.setWidth(segmentWidth, forSegment: segment.rawValue)
            if let axChildren, axChildren.indices.contains(segment.rawValue) {
                axChildren[segment.rawValue].setAccessibilityLabel(label)
            }
        }
    }

    /// Synchronizes the Bold, Italic, and Underline segments with the caret or selection. A locked
    /// (unloaded) RTFD body shows no active traits.
    func syncRichTextToolbarSelection() {
        guard let styleControl = richTextStyleControl else { return }
        guard isRichTextMode, !isRTFDBodyLocked else {
            for segment in RichTextStyleSegment.allCases {
                styleControl.setSelected(false, forSegment: segment.rawValue)
            }
            return
        }
        let traits = Self.activeRichTextTraits(
            in: replacementView.attributedString(),
            selectedRange: replacementView.selectedRange(),
            typingAttributes: replacementView.typingAttributes
        )
        styleControl.setSelected(traits.isBold, forSegment: RichTextStyleSegment.bold.rawValue)
        styleControl.setSelected(traits.isItalic, forSegment: RichTextStyleSegment.italic.rawValue)
        styleControl.setSelected(traits.isUnderlined, forSegment: RichTextStyleSegment.underline.rawValue)
    }

    @objc func richTextStyleSegmentChanged(_ sender: NSSegmentedControl) {
        guard let segment = RichTextStyleSegment(rawValue: sender.selectedSegment) else {
            syncRichTextToolbarSelection()
            return
        }
        switch segment {
        case .bold:
            applyRichTextBold(sender)
        case .italic:
            applyRichTextItalic(sender)
        case .underline:
            applyRichTextUnderline(sender)
        }
    }

    func updateRichTextModeUI() {
        let richActive = isRichTextMode
        richTextBar?.isHidden = !richActive
        richTextBarRule?.isHidden = !richActive

        replacementView.isRichText = richActive
        replacementView.importsGraphics = richActive
        replacementView.usesFontPanel = richActive
        replacementView.allowsUndo = true

        if richActive {
            if replacementView.attributedString().length == 0 {
                replacementView.typingAttributes = defaultRichTextTypingAttributes()
            }
            replacementView.onValidatedRichTextPaste = { [weak self] pasteboard, range in
                self?.handleRichTextPaste(from: pasteboard, at: range) ?? false
            }
            replacementView.onRichTextFormattingKeyEquivalent = { [weak self] command in
                guard let self,
                      self.isRichTextMode,
                      !self.isRTFDBodyLocked,
                      !self.hasImage,
                      !self.isBuiltInAITransform else {
                    return false
                }
                switch command {
                case .bold:
                    self.applyRichTextBold(nil)
                case .italic:
                    self.applyRichTextItalic(nil)
                case .underline:
                    self.applyRichTextUnderline(nil)
                }
                return true
            }
        } else {
            rtfdLoadFailed = false
            replacementView.onValidatedRichTextPaste = nil
            replacementView.onRichTextFormattingKeyEquivalent = nil
            // Strip any embedded attachments and rich attributes when leaving Rich Text mode.
            let fallback = RTFDRichTextCompiler.plainTextFallback(from: replacementView.attributedString())
            if replacementView.string != fallback {
                replacementView.string = fallback
            }
            lastTextLength = (replacementView.string as NSString).length
            replacementView.dtBindFont(style: .callout, family: .monospaced)
            replacementView.textColor = DevTypeTheme.textPrimary
        }

        updateRTFDLoadStateUI()
        updateRichTextBannerUI()
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
    }

    func updateRichTextBannerUI() {
        guard let banner = richTextBanner else { return }
        let showStashed = !isRichTextMode && stashedRichTextSnapshot != nil

        banner.isHidden = !showStashed
        richTextBannerRule?.isHidden = !showStashed
        if !showStashed {
            richTextBannerHeightConstraint?.constant = 0
            if isViewLoaded { view.layoutSubtreeIfNeeded() }
            return
        }

        let snapshot = ThemeEngine.shared.snapshot
        let diverged = isStashedRichTextDiverged
        richTextBannerIconView?.image = DevTypeTheme.tintedSymbol(
            diverged ? "exclamationmark.circle" : "doc.richtext",
            size: 12,
            weight: .semibold,
            color: diverged ? DevTypeTheme.statusOrange : DevTypeTheme.accentBright
        )
        richTextBannerLabel?.textColor = DevTypeTheme.textSecondary
        richTextBannerLabel?.stringValue = loc.s(
            diverged ? "editor.richtext.stashed.diverged" : "editor.richtext.stashed.notice"
        )
        richTextBannerHeightConstraint?.constant = max(32, snapshot.scaled(32))
        banner.applyTheme(snapshot)
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
    }

    func loadInitialRTFDIfNeeded() {
        guard let seed, seed.isRTFDFormatted, !seed.rtfdPath.isEmpty else { return }
        if let loaded = richTextStore.loadAttributedString(
            path: seed.rtfdPath,
            in: seed.mountOrigin?.richTextDirectory
        ) {
            applyMaterializedRTFDDocument(loaded)
        } else {
            rtfdLoadFailed = true
            updateRTFDLoadStateUI()
        }
    }

    @objc func retryRTFDLoad(_ sender: Any?) {
        loadInitialRTFDIfNeeded()
        if rtfdLoadFailed {
            announcement(loc.s("editor.richtext.loadFailed.retryFailed"))
        }
    }

    func applyMaterializedRTFDDocument(_ document: NSAttributedString) {
        applyLoadedRTFDDocument(document)
        loadedRTFDData = currentRTFDDataForDirtyCheck()
        rtfdLoadFailed = false
        updateInitialSnapshotAfterRTFDLoad()
        updateRTFDLoadStateUI()
    }

    func updateRTFDLoadStateUI() {
        let locked = isRTFDBodyLocked
        let controlsEditable = formState.areControlsEditable
        let bodyEditable = controlsEditable && !locked

        replacementView.isEditable = bodyEditable
        if let richTextStyleControl { setControlEnabled(richTextStyleControl, isEnabled: bodyEditable) }
        for button in richTextFormatButtons {
            setControlEnabled(button, isEnabled: bodyEditable)
        }
        if let macroButton { setControlEnabled(macroButton, isEnabled: bodyEditable) }
        if let fillInButton { setControlEnabled(fillInButton, isEnabled: bodyEditable) }
        if let imageButton { setControlEnabled(imageButton, isEnabled: bodyEditable) }
        if let rtfdLoadRetryButton { setControlEnabled(rtfdLoadRetryButton, isEnabled: controlsEditable) }

        if locked {
            rtfdLoadBanner?.isHidden = false
            rtfdLoadBannerTopConstraint?.constant = 6
            rtfdLoadBannerHeightConstraint?.constant = measuredRTFDLoadBannerHeight()
        } else {
            rtfdLoadBanner?.isHidden = true
            rtfdLoadBannerTopConstraint?.constant = 0
            rtfdLoadBannerHeightConstraint?.constant = 0
        }

        syncRichTextToolbarSelection()
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
        rebuildKeyViewLoop()
    }

    func measuredRTFDLoadBannerHeight(snapshot: ThemeSnapshot? = nil) -> CGFloat {
        let snapshot = snapshot ?? ThemeEngine.shared.snapshot
        let message = rtfdLoadBannerLabel.stringValue
        let font = rtfdLoadBannerLabel.font ?? snapshot.font(for: .micro, weight: .medium)
        let bounds = (message as NSString).boundingRect(
            with: NSSize(width: max(120, rtfdLoadBannerLabel.preferredMaxLayoutWidth), height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font]
        )
        let lineCap = 2 * ceil(font.boundingRectForFont.height) + 14
        let minHeight = max(28, snapshot.scaled(28))
        return max(minHeight, min(lineCap, ceil(bounds.height) + 14))
    }

    enum RTFDSavePlan: Equatable {
        /// Keep pointing at the existing package; nothing is staged or deleted.
        case reuseExisting(path: String)
        /// Stage the editor's document as a new package.
        case stageNew
    }

    /// An unchanged body keeps its package; a package that failed to load is never replaced by
    /// whatever stand-in the editor showed. Only an edited, loaded document stages a new one.
    static func rtfdSavePlan(
        existingRTFDPath: String,
        loadFailed: Bool,
        loadedData: Data?,
        currentData: Data?
    ) -> RTFDSavePlan {
        guard !existingRTFDPath.isEmpty else { return .stageNew }
        if loadFailed { return .reuseExisting(path: existingRTFDPath) }
        if let loadedData, let currentData, loadedData == currentData {
            return .reuseExisting(path: existingRTFDPath)
        }
        return .stageNew
    }

    func applyLoadedRTFDDocument(_ document: NSAttributedString) {
        guard isRichTextMode else { return }
        let normalized = ensureAttachmentAccessibilityDescriptions(in: document)
        replacementView.textStorage?.setAttributedString(normalized)
        lastTextLength = (replacementView.string as NSString).length
        syncRichTextToolbarSelection()
        refreshPreview()
    }

    /// Returns whether switching out of Rich Text mode would lose rich styling, embedded images,
    /// or an unloaded `.rtfd` package, requiring user confirmation.
    func needsConfirmationToLeaveRichTextMode() -> Bool {
        guard isRichTextMode else { return false }
        if rtfdLoadFailed { return true }
        return Self.hasRichFormattingOrAttachments(in: replacementView.attributedString())
    }

    /// Returns `true` when `attributedString` contains embedded attachments or non-default
    /// rich-text formatting (bold, italic, underline, strikethrough, links, background color,
    /// non-default font family/size, or non-default text color). Empty or unstyled bodies return `false`.
    static func hasRichFormattingOrAttachments(
        in attributedString: NSAttributedString,
        defaultFonts: [NSFont]? = nil,
        defaultColors: [NSColor]? = nil
    ) -> Bool {
        let length = attributedString.length
        guard length > 0 else { return false }

        let baselineFonts = defaultFonts ?? [
            DevTypeTheme.font(.body),
            DevTypeTheme.mono(.callout)
        ]
        let baselineColors = defaultColors ?? [
            DevTypeTheme.textPrimary,
            .textColor,
            .labelColor
        ]
        let fontManager = NSFontManager.shared
        var foundRichContent = false

        attributedString.enumerateAttributes(
            in: NSRange(location: 0, length: length),
            options: []
        ) { attrs, _, stop in
            if attrs[.attachment] is NSTextAttachment {
                foundRichContent = true
                stop.pointee = true
                return
            }
            if let underline = attrs[.underlineStyle] as? Int, underline != 0 {
                foundRichContent = true
                stop.pointee = true
                return
            }
            if let strike = attrs[.strikethroughStyle] as? Int, strike != 0 {
                foundRichContent = true
                stop.pointee = true
                return
            }
            if attrs[.link] != nil {
                foundRichContent = true
                stop.pointee = true
                return
            }
            if let backgroundColor = attrs[.backgroundColor] as? NSColor,
               let rgb = backgroundColor.usingColorSpace(.sRGB),
               rgb.alphaComponent > 0.01 {
                foundRichContent = true
                stop.pointee = true
                return
            }
            if let font = attrs[.font] as? NSFont {
                let traits = fontManager.traits(of: font)
                if traits.contains(.boldFontMask) || traits.contains(.italicFontMask) {
                    foundRichContent = true
                    stop.pointee = true
                    return
                }
                let matchesBaseline = baselineFonts.contains { baseline in
                    abs(font.pointSize - baseline.pointSize) <= 0.5 &&
                        font.familyName == baseline.familyName
                }
                if !matchesBaseline {
                    foundRichContent = true
                    stop.pointee = true
                    return
                }
            }
            if let color = attrs[.foregroundColor] as? NSColor {
                let matchesDefaultColor = baselineColors.contains { baseline in
                    colorsApproximatelyEqual(color, baseline)
                }
                if !matchesDefaultColor {
                    foundRichContent = true
                    stop.pointee = true
                    return
                }
            }
        }

        return foundRichContent
    }

    private static func colorsApproximatelyEqual(_ lhs: NSColor, _ rhs: NSColor) -> Bool {
        if lhs == rhs { return true }
        guard let c1 = lhs.usingColorSpace(.sRGB),
              let c2 = rhs.usingColorSpace(.sRGB) else {
            return false
        }
        let tolerance: CGFloat = 0.02
        return abs(c1.redComponent - c2.redComponent) <= tolerance &&
            abs(c1.greenComponent - c2.greenComponent) <= tolerance &&
            abs(c1.blueComponent - c2.blueComponent) <= tolerance &&
            abs(c1.alphaComponent - c2.alphaComponent) <= tolerance
    }

    static func activeRichTextTraits(
        in attributedString: NSAttributedString,
        selectedRange: NSRange,
        typingAttributes: [NSAttributedString.Key: Any]
    ) -> RichTextActiveTraits {
        let attrs: [NSAttributedString.Key: Any]
        if selectedRange.length > 0,
           selectedRange.location >= 0,
           selectedRange.location < attributedString.length {
            attrs = attributedString.attributes(at: selectedRange.location, effectiveRange: nil)
        } else if !typingAttributes.isEmpty {
            attrs = typingAttributes
        } else if attributedString.length > 0 {
            let probeIndex = min(max(selectedRange.location - 1, 0), attributedString.length - 1)
            attrs = attributedString.attributes(at: probeIndex, effectiveRange: nil)
        } else {
            attrs = [:]
        }

        let font = attrs[.font] as? NSFont
        let traits = font.map { NSFontManager.shared.traits(of: $0) } ?? []
        let underline = (attrs[.underlineStyle] as? Int) ?? 0
        return RichTextActiveTraits(
            isBold: traits.contains(.boldFontMask),
            isItalic: traits.contains(.italicFontMask),
            isUnderlined: underline != 0
        )
    }

    func currentRTFDDocumentSnapshot() -> NSAttributedString {
        NSAttributedString(attributedString: replacementView.attributedString())
    }

    func currentRTFDDataForDirtyCheck() -> Data? {
        guard isRichTextMode else { return nil }
        let attributed = replacementView.attributedString()
        let fullRange = NSRange(location: 0, length: attributed.length)
        return try? attributed.data(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        )
    }

    private func defaultRichTextTypingAttributes() -> [NSAttributedString.Key: Any] {
        [
            .font: DevTypeTheme.font(.body),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    // MARK: - Formatting actions

    @objc func applyRichTextBold(_ sender: Any?) {
        toggleRichTextFontTrait(.boldFontMask)
    }

    @objc func applyRichTextItalic(_ sender: Any?) {
        toggleRichTextFontTrait(.italicFontMask)
    }

    @objc func applyRichTextUnderline(_ sender: Any?) {
        guard isRichTextMode, !isRTFDBodyLocked, !hasImage, !isBuiltInAITransform else {
            syncRichTextToolbarSelection()
            return
        }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        let isEnabledAfterToggle: Bool
        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let current = (attrs[.underlineStyle] as? Int) ?? 0
            let nextValue = current == 0 ? NSUnderlineStyle.single.rawValue : 0
            attrs[.underlineStyle] = nextValue
            replacementView.typingAttributes = attrs
            isEnabledAfterToggle = nextValue != 0
            syncRichTextToolbarSelection()
            announceRichTextStyleChange(title: loc.s("editor.richtext.underline"), isOn: isEnabledAfterToggle)
            view.window?.makeFirstResponder(replacementView)
            return
        }
        let existing = (storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int) ?? 0
        let nextValue = existing == 0 ? NSUnderlineStyle.single.rawValue : 0
        isEnabledAfterToggle = nextValue != 0
        storage.beginEditing()
        storage.addAttribute(.underlineStyle, value: nextValue, range: range)
        storage.endEditing()
        replacementView.didChangeText()
        syncRichTextToolbarSelection()
        announceRichTextStyleChange(title: loc.s("editor.richtext.underline"), isOn: isEnabledAfterToggle)
        view.window?.makeFirstResponder(replacementView)
    }

    @objc func applyRichTextSmallerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: -2)
    }

    @objc func applyRichTextLargerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: 2)
    }

    @objc func showRichTextColorPanel(_ sender: Any?) {
        guard isRichTextMode, !isRTFDBodyLocked else { return }
        view.window?.makeFirstResponder(replacementView)
        WindowOrdering.orderNonActivatingFront(NSColorPanel.shared, context: "RichTextColorPanel")
    }

    @objc func insertRichTextInlineImage(_ sender: Any?) {
        guard isRichTextMode, !isRTFDBodyLocked, !hasImage, !isBuiltInAITransform else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .tiff, .webP, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let accessory = InlineImageAltTextAccessoryController(loc: loc)
        panel.accessoryView = accessory.view
        panel.isAccessoryViewDisclosed = true
        panel.delegate = accessory
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            // Captures `accessory` strongly for the panel's lifetime since `panel.delegate` is weak.
            let enteredAltText = accessory.altText
            guard let self, response == .OK, let url = panel.url else { return }
            self.embedValidatedImageFile(
                at: url,
                altText: enteredAltText,
                replacing: self.replacementView.selectedRange()
            )
        }
        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    private func toggleRichTextFontTrait(_ trait: NSFontTraitMask) {
        guard isRichTextMode, !isRTFDBodyLocked, !hasImage, !isBuiltInAITransform else {
            syncRichTextToolbarSelection()
            return
        }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        let fontManager = NSFontManager.shared
        let baseFont = DevTypeTheme.font(.body)
        let styleTitle = trait == .boldFontMask
            ? loc.s("editor.richtext.bold")
            : loc.s("editor.richtext.italic")

        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let currentFont = (attrs[.font] as? NSFont) ?? baseFont
            let hasTrait = fontManager.traits(of: currentFont).contains(trait)
            let updated = hasTrait
                ? fontManager.convert(currentFont, toNotHaveTrait: trait)
                : fontManager.convert(currentFont, toHaveTrait: trait)
            attrs[.font] = updated
            replacementView.typingAttributes = attrs
            syncRichTextToolbarSelection()
            announceRichTextStyleChange(title: styleTitle, isOn: !hasTrait)
            view.window?.makeFirstResponder(replacementView)
            return
        }

        let initialFont = (storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont) ?? baseFont
        let shouldRemove = fontManager.traits(of: initialFont).contains(trait)
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
            let current = (value as? NSFont) ?? baseFont
            let updated = shouldRemove
                ? fontManager.convert(current, toNotHaveTrait: trait)
                : fontManager.convert(current, toHaveTrait: trait)
            storage.addAttribute(.font, value: updated, range: subrange)
        }
        storage.endEditing()
        replacementView.didChangeText()
        syncRichTextToolbarSelection()
        announceRichTextStyleChange(title: styleTitle, isOn: !shouldRemove)
        view.window?.makeFirstResponder(replacementView)
    }

    private func adjustRichTextFontSize(delta: CGFloat) {
        guard isRichTextMode, !isRTFDBodyLocked, !hasImage, !isBuiltInAITransform else { return }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        let fontManager = NSFontManager.shared
        let baseFont = DevTypeTheme.font(.body)
        let minSize: CGFloat = 9
        let maxSize: CGFloat = 48

        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let current = (attrs[.font] as? NSFont) ?? baseFont
            let nextSize = min(maxSize, max(minSize, current.pointSize + delta))
            attrs[.font] = fontManager.convert(current, toSize: nextSize)
            replacementView.typingAttributes = attrs
            announcement(loc.s("ax.announce.editor.richtext.fontSize", Int(nextSize.rounded())))
            view.window?.makeFirstResponder(replacementView)
            return
        }

        var announcedSize = Int(baseFont.pointSize.rounded())
        var capturedSize = false
        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
            let current = (value as? NSFont) ?? baseFont
            let nextSize = min(maxSize, max(minSize, current.pointSize + delta))
            if !capturedSize {
                announcedSize = Int(nextSize.rounded())
                capturedSize = true
            }
            storage.addAttribute(.font, value: fontManager.convert(current, toSize: nextSize), range: subrange)
        }
        storage.endEditing()
        replacementView.didChangeText()
        announcement(loc.s("ax.announce.editor.richtext.fontSize", announcedSize))
        view.window?.makeFirstResponder(replacementView)
    }

    private func announceRichTextStyleChange(title: String, isOn: Bool) {
        let key = isOn ? "ax.announce.editor.richtext.styleOn" : "ax.announce.editor.richtext.styleOff"
        announcement(loc.s(key, title))
    }

    // MARK: - Validated Inline Image Paste & Drag-and-Drop

    func handleRichTextPaste(from pasteboard: NSPasteboard, at range: NSRange) -> Bool {
        guard isRichTextMode, !isRTFDBodyLocked else { return false }

        // 1. Pasted RTFD payload: validate all embedded attachments before inserting.
        if let rtfdData = pasteboard.data(forType: .rtfd) {
            guard let attributed = NSAttributedString(rtfd: rtfdData, documentAttributes: nil) else {
                reportRejectedRichTextAttachment()
                return true
            }
            guard (try? RichTextDocumentStore.prepareDocument(from: attributed)) != nil else {
                reportRejectedRichTextAttachment()
                return true
            }
            let normalized = ensureAttachmentAccessibilityDescriptions(in: attributed)
            return insertValidatedAttributedString(normalized, at: range)
        }

        // 2. Dropped or copied image file URLs.
        if let urls = pasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL], !urls.isEmpty {
            let imageURLs = urls.filter { url in
                ImageAttachmentStore.supportedExtensions.contains(url.pathExtension.lowercased())
            }
            if !imageURLs.isEmpty {
                var insertRange = range
                for url in imageURLs where embedValidatedImageFile(at: url, replacing: insertRange) {
                    insertRange = NSRange(location: insertRange.location + 1, length: 0)
                }
                return true
            }
            // Non-image files must never be embedded as arbitrary file wrappers in RTFD.
            reportRejectedRichTextAttachment()
            return true
        }

        // 3. Direct image data on the pasteboard (screenshots, copied images).
        if let pngData = pasteboard.data(forType: .png) {
            embedValidatedImageData(pngData, filename: "Attachment.png", replacing: range)
            return true
        }
        if let tiffData = pasteboard.data(forType: .tiff),
           let bitmap = NSBitmapImageRep(data: tiffData),
           let pngData = bitmap.representation(using: .png, properties: [:]) {
            embedValidatedImageData(pngData, filename: "Attachment.png", replacing: range)
            return true
        }
        return false
    }

    @discardableResult
    func embedValidatedImageFile(at url: URL, altText: String? = nil, replacing range: NSRange) -> Bool {
        let ext = url.pathExtension.lowercased()
        guard ImageAttachmentStore.supportedExtensions.contains(ext) else {
            reportRejectedRichTextAttachment()
            return false
        }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              !data.isEmpty else {
            reportRejectedRichTextAttachment()
            return false
        }
        let filename = url.lastPathComponent.isEmpty ? "Attachment.\(ext)" : url.lastPathComponent
        return embedValidatedImageData(data, filename: filename, altText: altText, replacing: range)
    }

    @discardableResult
    func embedValidatedImageData(
        _ data: Data,
        filename: String,
        altText: String? = nil,
        replacing range: NSRange
    ) -> Bool {
        guard RichTextDocumentStore.validateAttachmentImageData(data) else {
            reportRejectedRichTextAttachment()
            return false
        }
        guard currentAttachmentCount() < RichTextDocumentStore.maximumAttachmentCount else {
            reportRejectedRichTextAttachment()
            return false
        }
        let uniqueName = uniqueAttachmentFilename(for: filename)
        let description = InlineImageAltTextAccessoryController.resolvedAccessibilityDescription(
            altText: altText,
            filename: filename,
            loc: loc
        )
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = uniqueName
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        if let image = NSImage(data: data) {
            image.accessibilityDescription = description
            attachment.image = image
        }
        let attachmentString = NSMutableAttributedString(attachment: attachment)
        attachmentString.addAttribute(
            .toolTip,
            value: description,
            range: NSRange(location: 0, length: attachmentString.length)
        )
        return insertValidatedAttributedString(attachmentString, at: range)
    }

    private func ensureAttachmentAccessibilityDescriptions(in document: NSAttributedString) -> NSAttributedString {
        let mutable = NSMutableAttributedString(attributedString: document)
        let fullRange = NSRange(location: 0, length: mutable.length)
        mutable.enumerateAttribute(.attachment, in: fullRange, options: []) { value, range, _ in
            guard let attachment = value as? NSTextAttachment else { return }
            if attachment.image == nil, let data = attachment.fileWrapper?.regularFileContents {
                attachment.image = NSImage(data: data)
            }
            let existingDesc = attachment.image?.accessibilityDescription?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let toolTipDesc = (mutable.attribute(.toolTip, at: range.location, effectiveRange: nil) as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let filename = attachment.fileWrapper?.preferredFilename
                ?? attachment.fileWrapper?.filename
                ?? ""
            let resolved: String
            if let existingDesc, !existingDesc.isEmpty {
                resolved = existingDesc
            } else if let toolTipDesc, !toolTipDesc.isEmpty {
                resolved = toolTipDesc
            } else {
                resolved = InlineImageAltTextAccessoryController.resolvedAccessibilityDescription(
                    altText: nil,
                    filename: filename,
                    loc: loc
                )
            }
            attachment.image?.accessibilityDescription = resolved
            mutable.addAttribute(.toolTip, value: resolved, range: range)
        }
        return mutable
    }

    private func uniqueAttachmentFilename(for baseFilename: String) -> String {
        var existingNames = Set<String>()
        let attributed = replacementView.attributedString()
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, _ in
            if let attachment = value as? NSTextAttachment,
               let name = attachment.fileWrapper?.preferredFilename ?? attachment.fileWrapper?.filename,
               !name.isEmpty {
                existingNames.insert(name)
            }
        }
        if !existingNames.contains(baseFilename) {
            return baseFilename
        }
        let nsName = baseFilename as NSString
        let ext = nsName.pathExtension
        let stem = nsName.deletingPathExtension
        var suffix = 2
        while true {
            let candidate = ext.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(ext)"
            if !existingNames.contains(candidate) {
                return candidate
            }
            suffix += 1
        }
    }

    @discardableResult
    private func insertValidatedAttributedString(
        _ attributed: NSAttributedString,
        at range: NSRange
    ) -> Bool {
        guard let storage = replacementView.textStorage else { return false }
        let safeLocation = min(max(range.location, 0), storage.length)
        let safeLength = min(max(range.length, 0), storage.length - safeLocation)
        let safeRange = NSRange(location: safeLocation, length: safeLength)
        storage.beginEditing()
        storage.replaceCharacters(in: safeRange, with: attributed)
        storage.endEditing()
        replacementView.setSelectedRange(NSRange(location: safeLocation + attributed.length, length: 0))
        lastTextLength = (replacementView.string as NSString).length
        replacementView.didChangeText()
        return true
    }

    private func currentAttachmentCount() -> Int {
        var count = 0
        let attributed = replacementView.attributedString()
        attributed.enumerateAttribute(
            .attachment,
            in: NSRange(location: 0, length: attributed.length),
            options: []
        ) { value, _, _ in
            if value is NSTextAttachment {
                count += 1
            }
        }
        return count
    }

    private func reportRejectedRichTextAttachment() {
        let message = loc.s("editor.richtext.imageRejected")
        dispatch(.saveFailed(message))
    }
}
