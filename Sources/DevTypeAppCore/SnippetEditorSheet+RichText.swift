import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {

    // MARK: - WYSIWYG Rich Text (RTFD) composer

    var isRichTextMode: Bool {
        richTextChip?.isOn ?? false
    }

    var isRichTextBodyLocked: Bool {
        isRichTextMode && rtfdLoadFailed
    }

    var isStashedRichTextDiverged: Bool {
        guard let fallback = stashedRichTextPlainFallback else { return false }
        return replacementView.string != fallback
    }

    /// Slim Rich Text formatting toolbar revealed inside `editorContainer` while `Rich Text` is on.
    func makeRichTextToolbar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true

        let boldBtn = RichTextToggleIconButton(
            symbol: "bold",
            title: loc.s("editor.richtext.bold"),
            target: self,
            action: #selector(applyRichTextBold(_:))
        )
        let italicBtn = RichTextToggleIconButton(
            symbol: "italic",
            title: loc.s("editor.richtext.italic"),
            target: self,
            action: #selector(applyRichTextItalic(_:))
        )
        let underlineBtn = RichTextToggleIconButton(
            symbol: "underline",
            title: loc.s("editor.richtext.underline"),
            target: self,
            action: #selector(applyRichTextUnderline(_:))
        )
        richTextBoldButton = boldBtn
        richTextItalicButton = italicBtn
        richTextUnderlineButton = underlineBtn

        let smallerBtn = MarkdownIconButton(
            symbol: "textformat.size.smaller",
            title: loc.s("editor.richtext.smaller"),
            target: self,
            action: #selector(applyRichTextSmallerFont(_:))
        )
        let largerBtn = MarkdownIconButton(
            symbol: "textformat.size.larger",
            title: loc.s("editor.richtext.larger"),
            target: self,
            action: #selector(applyRichTextLargerFont(_:))
        )
        let colorBtn = MarkdownIconButton(
            symbol: "paintpalette",
            title: loc.s("editor.richtext.color"),
            target: self,
            action: #selector(showRichTextColorPanel(_:))
        )
        let imageBtn = MarkdownIconButton(
            symbol: "photo.badge.plus",
            title: loc.s("editor.richtext.insertImage"),
            target: self,
            action: #selector(insertRichTextInlineImage(_:))
        )

        richTextFormatButtons = [
            boldBtn, italicBtn, underlineBtn, smallerBtn, largerBtn, colorBtn, imageBtn
        ]
        let formatStack = NSStackView(views: richTextFormatButtons)
        formatStack.orientation = .horizontal
        formatStack.alignment = .centerY
        formatStack.spacing = 4
        formatStack.translatesAutoresizingMaskIntoConstraints = false

        bar.addSubview(formatStack)
        NSLayoutConstraint.activate([
            formatStack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            formatStack.centerYAnchor.constraint(equalTo: bar.centerYAnchor)
        ])
        return bar
    }

    /// Inline banner inside `editorContainer` showing either the RTFD load-failure recovery bar
    /// (with Retry) or the subtle stashed-formatting notice while outside Rich Text mode.
    func makeRichTextBanner() -> ThemedSurfaceView {
        let banner = ThemedSurfaceView(
            background: { [weak self] in
                guard let self else { return nil }
                return self.isRichTextBodyLocked
                    ? DevTypeTheme.statusOrange.withAlphaComponent(0.12)
                    : DevTypeTheme.accent.withAlphaComponent(0.08)
            },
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

        let retryButton = ThemedButton(
            background: { DevTypeTheme.statusOrange.withAlphaComponent(0.20) },
            border: {
                ThemeEngine.currentSnapshot.differentiateWithoutColor
                    ? DevTypeTheme.statusOrange
                    : DevTypeTheme.statusOrange.withAlphaComponent(0.55)
            },
            borderWidth: 1,
            cornerRadius: 6,
            observesDisplayOptions: true
        )
        retryButton.translatesAutoresizingMaskIntoConstraints = false
        retryButton.isBordered = false
        retryButton.isHidden = true
        retryButton.setThemedAttributedTitle(
            loc.s("editor.richtext.loadFailed.retry"),
            style: .tiny,
            weight: .semibold,
            color: { DevTypeTheme.textPrimary }
        )
        retryButton.target = self
        retryButton.action = #selector(retryLoadInitialRTFD(_:))
        retryButton.setContentHuggingPriority(.required, for: .horizontal)
        retryButton.setContentCompressionResistancePriority(.required, for: .horizontal)
        retryButton.setAccessibilityRole(NSAccessibility.Role.button)
        retryButton.setAccessibilityLabel(loc.s("editor.richtext.loadFailed.retry"))
        retryButton.dtBindHeight(base: 22)
        rtfdRecoveryRetryButton = retryButton

        let stack = NSStackView(views: [iconView, label, retryButton])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 6
        stack.translatesAutoresizingMaskIntoConstraints = false

        banner.addSubview(stack)
        NSLayoutConstraint.activate([
            iconView.widthAnchor.constraint(equalToConstant: 13),
            iconView.heightAnchor.constraint(equalToConstant: 13),
            retryButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 56),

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
        syncRichTextToolbarStates()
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

    func updateRichTextModeUI() {
        let richActive = isRichTextMode
        richTextBar?.isHidden = !richActive
        richTextBarRule?.isHidden = !richActive
        richTextBarHeightConstraint?.constant = richActive
            ? max(28, ThemeEngine.shared.snapshot.scaled(28))
            : 0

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
                      !self.isRichTextBodyLocked,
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

        applyRichTextLockAndBannerState()
        syncRichTextToolbarStates()

        if isViewLoaded { view.layoutSubtreeIfNeeded() }
    }

    func applyRichTextLockAndBannerState() {
        let bodyEditable = !isSaving && !isRichTextBodyLocked
        replacementView.isEditable = bodyEditable
        if let macroButton { setControlEnabled(macroButton, isEnabled: bodyEditable) }
        if let fillInButton { setControlEnabled(fillInButton, isEnabled: bodyEditable) }
        for button in richTextFormatButtons {
            setControlEnabled(button, isEnabled: bodyEditable)
        }
        if let rtfdRecoveryRetryButton {
            setControlEnabled(rtfdRecoveryRetryButton, isEnabled: !isSaving)
        }
        updateRichTextBannerUI()
    }

    func updateRichTextBannerUI() {
        guard let banner = richTextBanner else { return }
        let showRecovery = isRichTextBodyLocked
        let showStashed = !isRichTextMode && stashedRichTextSnapshot != nil
        let visible = showRecovery || showStashed

        banner.isHidden = !visible
        richTextBannerRule?.isHidden = !visible
        if !visible {
            rtfdRecoveryRetryButton?.isHidden = true
            richTextBannerHeightConstraint?.constant = 0
            if isViewLoaded { view.layoutSubtreeIfNeeded() }
            return
        }

        let snapshot = ThemeEngine.shared.snapshot
        if showRecovery {
            richTextBannerIconView?.image = DevTypeTheme.tintedSymbol(
                "exclamationmark.triangle.fill",
                size: 12,
                weight: .semibold,
                color: DevTypeTheme.statusOrange
            )
            richTextBannerLabel?.textColor = DevTypeTheme.textPrimary
            richTextBannerLabel?.stringValue = loc.s("editor.richtext.loadFailed.banner")
            rtfdRecoveryRetryButton?.isHidden = false
            richTextBannerHeightConstraint?.constant = max(36, snapshot.scaled(36))
        } else {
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
            rtfdRecoveryRetryButton?.isHidden = true
            richTextBannerHeightConstraint?.constant = max(32, snapshot.scaled(32))
        }
        banner.applyTheme(snapshot)
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
    }

    func loadInitialRTFDIfNeeded() {
        guard let seed, seed.isRTFDFormatted, !seed.rtfdPath.isEmpty else { return }
        if let loaded = RichTextDocumentStore.shared.loadAttributedString(path: seed.rtfdPath) {
            applyLoadedRTFDDocument(loaded)
            loadedRTFDData = currentRTFDDataForDirtyCheck()
            rtfdLoadFailed = false
        } else {
            rtfdLoadFailed = true
        }
        applyRichTextLockAndBannerState()
        syncRichTextToolbarStates()
    }

    func handleLoadedRTFDDocument(_ document: NSAttributedString) {
        applyLoadedRTFDDocument(document)
        loadedRTFDData = currentRTFDDataForDirtyCheck()
        rtfdLoadFailed = false
        updateInitialSnapshotForLoadedRTFD(
            body: replacementView.string,
            rtfdData: loadedRTFDData
        )
        applyRichTextLockAndBannerState()
        syncRichTextToolbarStates()
        rebuildKeyViewLoop()
    }

    @objc func retryLoadInitialRTFD(_ sender: Any?) {
        guard isRichTextMode,
              rtfdLoadFailed,
              !isSaving,
              let path = seed?.rtfdPath,
              !path.isEmpty else { return }
        if let loaded = RichTextDocumentStore.shared.loadAttributedString(path: path) {
            handleLoadedRTFDDocument(loaded)
        } else {
            announcement(loc.s("editor.richtext.loadFailed.retryFailed"))
        }
    }

    func syncRichTextToolbarStates() {
        guard isRichTextMode else {
            richTextBoldButton?.isOn = false
            richTextItalicButton?.isOn = false
            richTextUnderlineButton?.isOn = false
            return
        }
        let range = replacementView.selectedRange()
        let attrs: [NSAttributedString.Key: Any]
        if range.length == 0 {
            attrs = replacementView.typingAttributes
        } else if let storage = replacementView.textStorage, range.location < storage.length {
            attrs = storage.attributes(at: range.location, effectiveRange: nil)
        } else {
            attrs = replacementView.typingAttributes
        }

        let font = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(.body)
        let traits = NSFontManager.shared.traits(of: font)
        richTextBoldButton?.isOn = traits.contains(.boldFontMask)
        richTextItalicButton?.isOn = traits.contains(.italicFontMask)
        let underlineStyle = (attrs[.underlineStyle] as? Int) ?? 0
        richTextUnderlineButton?.isOn = underlineStyle != 0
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
        replacementView.textStorage?.setAttributedString(document)
        lastTextLength = (replacementView.string as NSString).length
        syncRichTextToolbarStates()
        refreshPreview()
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
        guard isRichTextMode, !isRichTextBodyLocked, !hasImage, !isBuiltInAITransform else { return }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let current = (attrs[.underlineStyle] as? Int) ?? 0
            attrs[.underlineStyle] = current == 0 ? NSUnderlineStyle.single.rawValue : 0
            replacementView.typingAttributes = attrs
            syncRichTextToolbarStates()
            view.window?.makeFirstResponder(replacementView)
            return
        }
        let existing = (storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int) ?? 0
        let nextValue = existing == 0 ? NSUnderlineStyle.single.rawValue : 0
        storage.beginEditing()
        storage.addAttribute(.underlineStyle, value: nextValue, range: range)
        storage.endEditing()
        replacementView.didChangeText()
        syncRichTextToolbarStates()
        view.window?.makeFirstResponder(replacementView)
    }

    @objc func applyRichTextSmallerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: -2)
    }

    @objc func applyRichTextLargerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: 2)
    }

    @objc func showRichTextColorPanel(_ sender: Any?) {
        guard isRichTextMode, !isRichTextBodyLocked else { return }
        view.window?.makeFirstResponder(replacementView)
        NSColorPanel.shared.orderFront(sender)
    }

    @objc func insertRichTextInlineImage(_ sender: Any?) {
        guard isRichTextMode, !isRichTextBodyLocked, !hasImage, !isBuiltInAITransform else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .gif, .tiff, .webP, .heic]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        let completion: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.embedValidatedImageFile(at: url, replacing: self.replacementView.selectedRange())
        }
        if let window = view.window {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            completion(panel.runModal())
        }
    }

    private func toggleRichTextFontTrait(_ trait: NSFontTraitMask) {
        guard isRichTextMode, !isRichTextBodyLocked, !hasImage, !isBuiltInAITransform else { return }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        let fontManager = NSFontManager.shared
        let baseFont = DevTypeTheme.font(.body)

        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let currentFont = (attrs[.font] as? NSFont) ?? baseFont
            let hasTrait = fontManager.traits(of: currentFont).contains(trait)
            let updated = hasTrait
                ? fontManager.convert(currentFont, toNotHaveTrait: trait)
                : fontManager.convert(currentFont, toHaveTrait: trait)
            attrs[.font] = updated
            replacementView.typingAttributes = attrs
            syncRichTextToolbarStates()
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
        syncRichTextToolbarStates()
        view.window?.makeFirstResponder(replacementView)
    }

    private func adjustRichTextFontSize(delta: CGFloat) {
        guard isRichTextMode, !isRichTextBodyLocked, !hasImage, !isBuiltInAITransform else { return }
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
            view.window?.makeFirstResponder(replacementView)
            return
        }

        storage.beginEditing()
        storage.enumerateAttribute(.font, in: range, options: []) { value, subrange, _ in
            let current = (value as? NSFont) ?? baseFont
            let nextSize = min(maxSize, max(minSize, current.pointSize + delta))
            storage.addAttribute(.font, value: fontManager.convert(current, toSize: nextSize), range: subrange)
        }
        storage.endEditing()
        replacementView.didChangeText()
        view.window?.makeFirstResponder(replacementView)
    }

    // MARK: - Validated Inline Image Paste & Drag-and-Drop

    func handleRichTextPaste(from pasteboard: NSPasteboard, at range: NSRange) -> Bool {
        guard isRichTextMode, !isRichTextBodyLocked else { return false }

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
            return insertValidatedAttributedString(attributed, at: range)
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
    func embedValidatedImageFile(at url: URL, replacing range: NSRange) -> Bool {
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
        return embedValidatedImageData(data, filename: filename, replacing: range)
    }

    @discardableResult
    func embedValidatedImageData(_ data: Data, filename: String, replacing range: NSRange) -> Bool {
        guard RichTextDocumentStore.validateAttachmentImageData(data) else {
            reportRejectedRichTextAttachment()
            return false
        }
        guard currentAttachmentCount() < RichTextDocumentStore.maximumAttachmentCount else {
            reportRejectedRichTextAttachment()
            return false
        }
        let wrapper = FileWrapper(regularFileWithContents: data)
        wrapper.preferredFilename = filename
        let attachment = NSTextAttachment(fileWrapper: wrapper)
        if let image = NSImage(data: data) {
            attachment.image = image
        }
        let attachmentString = NSAttributedString(attachment: attachment)
        return insertValidatedAttributedString(attachmentString, at: range)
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

// MARK: - Stateful Rich Text toggle button

final class RichTextToggleIconButton: NSButton, ThemeReactive {
    private let symbolName: String
    private var hovering = false { didSet { needsDisplay = true } }
    private let focusRing = DevTypeFocusRing()
    private var lastSnapshot: ThemeSnapshot = ThemeEngine.shared.snapshot

    var isShowingFocusRing: Bool { focusRing.shouldDraw(for: self) }
    var isShowingNonColorIndicator: Bool { lastSnapshot.differentiateWithoutColor && isOn }
    var activeBorderWidth: CGFloat { isOn ? lastSnapshot.strongBorderWidth : lastSnapshot.borderWidth }
    func setHoveringForTesting(_ value: Bool) { hovering = value }

    var isOn: Bool = false {
        didSet {
            setAccessibilityValue(isOn ? 1 : 0)
            invalidateIntrinsicContentSize()
            needsDisplay = true
        }
    }

    override var isEnabled: Bool {
        didSet { needsDisplay = true }
    }

    init(symbol: String, title: String, target: AnyObject?, action: Selector?) {
        self.symbolName = symbol
        super.init(frame: .zero)
        self.title = ""
        self.target = target
        self.action = action
        self.toolTip = title
        isBordered = false
        wantsLayer = true
        focusRingType = .none
        translatesAutoresizingMaskIntoConstraints = false
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.required, for: .horizontal)
        setAccessibilityRole(NSAccessibility.Role.checkBox)
        setAccessibilityLabel(title)
        setAccessibilityValue(0)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        lastSnapshot = snapshot
        invalidateIntrinsicContentSize()
        needsDisplay = true
    }

    override var intrinsicContentSize: NSSize {
        let indicatorWidth: CGFloat = isShowingNonColorIndicator ? lastSnapshot.scaled(8) + 2 : 0
        return NSSize(width: ceil(24 + indicatorWidth), height: 20)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        replaceTrackingAreaOverBounds()
    }

    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        focusRing.attach(to: self)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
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
        let effectiveHover = hovering && isEnabled
        let lineWidth = activeBorderWidth
        let inset = lineWidth / 2
        let rect = bounds.insetBy(dx: inset, dy: inset)
        let path = NSBezierPath(roundedRect: rect, xRadius: 5, yRadius: 5)

        if isOn {
            DevTypeTheme.accent.withAlphaComponent(effectiveHover ? 0.34 : 0.24).setFill()
            path.fill()
            if lastSnapshot.increaseContrast {
                DevTypeTheme.accentBright.setStroke()
            } else {
                DevTypeTheme.accent.withAlphaComponent(0.65).setStroke()
            }
            path.lineWidth = lineWidth
            path.stroke()
        } else if effectiveHover {
            DevTypeTheme.accent.withAlphaComponent(0.18).setFill()
            path.fill()
            DevTypeTheme.accent.withAlphaComponent(0.45).setStroke()
            path.lineWidth = lineWidth
            path.stroke()
        }

        let color = isOn
            ? DevTypeTheme.accentBright
            : (effectiveHover ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary)
        let fraction: CGFloat = isEnabled ? 1.0 : 0.4

        if isShowingNonColorIndicator,
           let checkIcon = DevTypeTheme.tintedSymbol(
               "checkmark",
               size: lastSnapshot.scaled(8),
               weight: .bold,
               color: color
           ),
           let icon = DevTypeTheme.tintedSymbol(symbolName, size: 10.5, weight: .semibold, color: color) {
            let spacing: CGFloat = 2
            let totalWidth = checkIcon.size.width + spacing + icon.size.width
            let startX = (bounds.width - totalWidth) / 2
            checkIcon.draw(
                in: NSRect(
                    x: startX,
                    y: (bounds.height - checkIcon.size.height) / 2,
                    width: checkIcon.size.width,
                    height: checkIcon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
            icon.draw(
                in: NSRect(
                    x: startX + checkIcon.size.width + spacing,
                    y: (bounds.height - icon.size.height) / 2,
                    width: icon.size.width,
                    height: icon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
        } else if let icon = DevTypeTheme.tintedSymbol(symbolName, size: 10.5, weight: .semibold, color: color) {
            icon.draw(
                in: NSRect(
                    x: (bounds.width - icon.size.width) / 2,
                    y: (bounds.height - icon.size.height) / 2,
                    width: icon.size.width,
                    height: icon.size.height
                ),
                from: .zero,
                operation: .sourceOver,
                fraction: fraction,
                respectFlipped: true,
                hints: nil
            )
        }
        DevTypeTheme.drawFocusRing(for: self, cornerRadius: 5, policy: focusRing)
    }
}
