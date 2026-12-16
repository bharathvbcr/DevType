import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {

    // MARK: - WYSIWYG Rich Text (RTFD) composer

    var isRichTextMode: Bool {
        richTextChip?.isOn ?? false
    }

    /// Slim Rich Text formatting toolbar revealed inside `editorContainer` while `Rich Text` is on.
    func makeRichTextToolbar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false
        bar.isHidden = true

        let boldBtn = MarkdownIconButton(
            symbol: "bold",
            title: loc.s("editor.richtext.bold"),
            target: self,
            action: #selector(applyRichTextBold(_:))
        )
        let italicBtn = MarkdownIconButton(
            symbol: "italic",
            title: loc.s("editor.richtext.italic"),
            target: self,
            action: #selector(applyRichTextItalic(_:))
        )
        let underlineBtn = MarkdownIconButton(
            symbol: "underline",
            title: loc.s("editor.richtext.underline"),
            target: self,
            action: #selector(applyRichTextUnderline(_:))
        )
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
        } else {
            replacementView.onValidatedRichTextPaste = nil
            // Strip any embedded attachments and rich attributes when leaving Rich Text mode.
            let fallback = RTFDRichTextCompiler.plainTextFallback(from: replacementView.attributedString())
            if replacementView.string != fallback {
                replacementView.string = fallback
            }
            replacementView.dtBindFont(style: .callout, family: .monospaced)
            replacementView.textColor = DevTypeTheme.textPrimary
        }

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
        guard isRichTextMode, !hasImage, !isBuiltInAITransform else { return }
        guard let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        if range.length == 0 {
            var attrs = replacementView.typingAttributes
            let current = (attrs[.underlineStyle] as? Int) ?? 0
            attrs[.underlineStyle] = current == 0 ? NSUnderlineStyle.single.rawValue : 0
            replacementView.typingAttributes = attrs
            view.window?.makeFirstResponder(replacementView)
            return
        }
        let existing = (storage.attribute(.underlineStyle, at: range.location, effectiveRange: nil) as? Int) ?? 0
        let nextValue = existing == 0 ? NSUnderlineStyle.single.rawValue : 0
        storage.beginEditing()
        storage.addAttribute(.underlineStyle, value: nextValue, range: range)
        storage.endEditing()
        replacementView.didChangeText()
        view.window?.makeFirstResponder(replacementView)
    }

    @objc func applyRichTextSmallerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: -2)
    }

    @objc func applyRichTextLargerFont(_ sender: Any?) {
        adjustRichTextFontSize(delta: 2)
    }

    @objc func showRichTextColorPanel(_ sender: Any?) {
        guard isRichTextMode else { return }
        view.window?.makeFirstResponder(replacementView)
        NSColorPanel.shared.orderFront(sender)
    }

    @objc func insertRichTextInlineImage(_ sender: Any?) {
        guard isRichTextMode, !hasImage, !isBuiltInAITransform else { return }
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
        guard isRichTextMode, !hasImage, !isBuiltInAITransform else { return }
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
        view.window?.makeFirstResponder(replacementView)
    }

    private func adjustRichTextFontSize(delta: CGFloat) {
        guard isRichTextMode, !hasImage, !isBuiltInAITransform else { return }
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
        guard isRichTextMode else { return false }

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
