import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    static let richTextInspectorHeight: CGFloat = 32

    private static let standardFontFamilies: [String] = [
        "Helvetica Neue",
        "SF Pro Text",
        "Avenir Next",
        "Georgia",
        "Times New Roman",
        "Menlo",
        "Courier New",
    ]

    private static let standardFontSizes: [CGFloat] = [
        10, 11, 12, 13, 14, 16, 18, 20, 24, 28, 36,
    ]

    // MARK: - Rich-Document Inspector Bar

    func makeRichTextInspectorBar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        let family = NSPopUpButton()
        family.translatesAutoresizingMaskIntoConstraints = false
        family.controlSize = .small
        family.font = DevTypeTheme.font(11, .medium)
        family.setAccessibilityLabel(loc.s("editor.richText.fontFamily"))
        family.toolTip = loc.s("editor.richText.fontFamily")
        family.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let available = Set(NSFontManager.shared.availableFontFamilies)
        let families = Self.standardFontFamilies.filter { available.contains($0) }
        let menuFamilies = families.isEmpty ? [NSFont.systemFont(ofSize: 13).familyName ?? "Helvetica Neue"] : families
        for name in menuFamilies {
            family.addItem(withTitle: name)
        }
        family.target = self
        family.action = #selector(richTextFontFamilyChanged(_:))
        fontFamilyPopup = family

        let sizePopup = NSPopUpButton()
        sizePopup.translatesAutoresizingMaskIntoConstraints = false
        sizePopup.controlSize = .small
        sizePopup.font = DevTypeTheme.font(11, .medium)
        sizePopup.setAccessibilityLabel(loc.s("editor.richText.fontSize"))
        sizePopup.toolTip = loc.s("editor.richText.fontSize")
        for size in Self.standardFontSizes {
            sizePopup.addItem(withTitle: "\(Int(size))")
            sizePopup.lastItem?.representedObject = size
        }
        if let defaultIdx = Self.standardFontSizes.firstIndex(of: 13) {
            sizePopup.selectItem(at: defaultIdx)
        }
        sizePopup.target = self
        sizePopup.action = #selector(richTextFontSizeChanged(_:))
        fontSizePopup = sizePopup

        let bold = makeInspectorButton(
            symbol: "bold",
            label: loc.s("editor.richText.bold"),
            action: #selector(richTextToggleBold(_:))
        )
        boldButton = bold

        let italic = makeInspectorButton(
            symbol: "italic",
            label: loc.s("editor.richText.italic"),
            action: #selector(richTextToggleItalic(_:))
        )
        italicButton = italic

        let underline = makeInspectorButton(
            symbol: "underline",
            label: loc.s("editor.richText.underline"),
            action: #selector(richTextToggleUnderline(_:))
        )
        underlineButton = underline

        let colorWell = NSColorWell()
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.color = DevTypeTheme.textPrimary
        colorWell.colorWellStyle = .minimal
        colorWell.target = self
        colorWell.action = #selector(richTextColorChanged(_:))
        colorWell.setAccessibilityLabel(loc.s("editor.richText.color"))
        colorWell.toolTip = loc.s("editor.richText.color")
        textColorWell = colorWell

        let link = makeInspectorButton(
            symbol: "link",
            label: loc.s("editor.richText.link"),
            action: #selector(richTextInsertLink(_:))
        )
        linkButton = link

        let inlineImage = makeInspectorButton(
            symbol: "photo.badge.plus",
            label: loc.s("editor.richText.inlineImage"),
            action: #selector(richTextInsertInlineImage(_:))
        )
        inlineImageButton = inlineImage

        let stack = NSStackView(views: [family, sizePopup, bold, italic, underline, colorWell, link, inlineImage])
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4

        bar.addSubview(stack)
        NSLayoutConstraint.activate([
            family.widthAnchor.constraint(greaterThanOrEqualToConstant: 112),
            family.widthAnchor.constraint(lessThanOrEqualToConstant: 150),
            sizePopup.widthAnchor.constraint(equalToConstant: 52),
            colorWell.widthAnchor.constraint(equalToConstant: 24),
            colorWell.heightAnchor.constraint(equalToConstant: 20),

            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 2),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -2),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
        ])
        return bar
    }

    private func makeInspectorButton(symbol: String, label: String, action: Selector) -> NSButton {
        let button = NSButton()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.imageScaling = .scaleProportionallyDown
        button.contentTintColor = DevTypeTheme.textSecondary
        button.target = self
        button.action = action
        button.toolTip = label
        button.setAccessibilityLabel(label)
        NSLayoutConstraint.activate([
            button.widthAnchor.constraint(equalToConstant: 24),
            button.heightAnchor.constraint(equalToConstant: 22),
        ])
        return button
    }

    // MARK: - Mode Switching

    func applyRichTextMode(isPlainText: Bool, stripFormatting: Bool) {
        replacementView.isRichText = !isPlainText
        replacementView.importsGraphics = !isPlainText
        richTextInspectorBar?.isHidden = isPlainText
        richTextInspectorRule?.isHidden = isPlainText
        richTextInspectorHeightConstraint?.constant = isPlainText ? 0 : Self.richTextInspectorHeight

        if isPlainText {
            if stripFormatting {
                let clean = RichTextAttachmentStore.plainTextFallback(from: replacementView.attributedString())
                replacementView.string = clean
            }
            replacementView.font = DevTypeTheme.mono(12.5)
            replacementView.textColor = DevTypeTheme.textPrimary
        } else {
            if replacementView.attributedString().length == 0 {
                replacementView.typingAttributes = [
                    .font: DevTypeTheme.font(13),
                    .foregroundColor: DevTypeTheme.textPrimary,
                ]
            }
            syncRichTextInspectorWithSelection()
        }
        refreshPreview()
    }

    func syncRichTextInspectorWithSelection() {
        guard replacementView.isRichText else { return }
        let attrs = activeTextAttributes()
        let font = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(13)
        let traits = NSFontManager.shared.traits(of: font)

        if let familyName = font.familyName, let popup = fontFamilyPopup {
            if popup.item(withTitle: familyName) == nil {
                popup.addItem(withTitle: familyName)
            }
            popup.selectItem(withTitle: familyName)
        }
        if let sizePopup = fontSizePopup {
            let rounded = Int(font.pointSize.rounded())
            if let item = sizePopup.item(withTitle: "\(rounded)") {
                sizePopup.select(item)
            }
        }

        let isBold = traits.contains(.boldFontMask)
        let isItalic = traits.contains(.italicFontMask)
        let underlineStyle = (attrs[.underlineStyle] as? Int) ?? 0
        let isUnderlined = underlineStyle != 0

        styleToggleInspectorButton(boldButton, active: isBold)
        styleToggleInspectorButton(italicButton, active: isItalic)
        styleToggleInspectorButton(underlineButton, active: isUnderlined)

        if let color = attrs[.foregroundColor] as? NSColor {
            textColorWell?.color = color
        }
        styleToggleInspectorButton(linkButton, active: attrs[.link] != nil)
    }

    private func styleToggleInspectorButton(_ button: NSButton?, active: Bool) {
        guard let button else { return }
        button.layer?.backgroundColor = active
            ? DevTypeTheme.accent.withAlphaComponent(0.26).cgColor
            : NSColor.clear.cgColor
        button.contentTintColor = active ? DevTypeTheme.accentBright : DevTypeTheme.textSecondary
    }

    private func activeTextAttributes() -> [NSAttributedString.Key: Any] {
        guard let storage = replacementView.textStorage, storage.length > 0 else {
            return replacementView.typingAttributes
        }
        let range = replacementView.selectedRange()
        if range.length > 0, range.location < storage.length {
            return storage.attributes(at: range.location, effectiveRange: nil)
        }
        return replacementView.typingAttributes
    }

    private func mutateSelectedAttributes(_ transform: (inout [NSAttributedString.Key: Any]) -> Void) {
        guard replacementView.isRichText, let storage = replacementView.textStorage else { return }
        let range = replacementView.selectedRange()
        if range.length == 0 {
            var typing = replacementView.typingAttributes
            transform(&typing)
            replacementView.typingAttributes = typing
            syncRichTextInspectorWithSelection()
            return
        }
        guard replacementView.shouldChangeText(in: range, replacementString: nil) else { return }
        storage.beginEditing()
        storage.enumerateAttributes(in: range, options: []) { attrs, subrange, _ in
            var updated = attrs
            transform(&updated)
            storage.setAttributes(updated, range: subrange)
        }
        storage.endEditing()
        replacementView.didChangeText()
        syncRichTextInspectorWithSelection()
    }

    // MARK: - Formatting Actions

    @objc private func richTextFontFamilyChanged(_ sender: NSPopUpButton) {
        guard let family = sender.titleOfSelectedItem else { return }
        mutateSelectedAttributes { attrs in
            let current = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(13)
            attrs[.font] = NSFontManager.shared.convert(current, toFamily: family)
        }
    }

    @objc private func richTextFontSizeChanged(_ sender: NSPopUpButton) {
        guard let size = sender.selectedItem?.representedObject as? CGFloat else { return }
        mutateSelectedAttributes { attrs in
            let current = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(13)
            attrs[.font] = NSFontManager.shared.convert(current, toSize: size)
        }
    }

    @objc private func richTextToggleBold(_ sender: Any?) {
        let currentFont = (activeTextAttributes()[.font] as? NSFont) ?? DevTypeTheme.font(13)
        let enable = !NSFontManager.shared.traits(of: currentFont).contains(.boldFontMask)
        mutateSelectedAttributes { attrs in
            let font = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(13)
            attrs[.font] = enable
                ? NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask)
                : NSFontManager.shared.convert(font, toNotHaveTrait: .boldFontMask)
        }
    }

    @objc private func richTextToggleItalic(_ sender: Any?) {
        let currentFont = (activeTextAttributes()[.font] as? NSFont) ?? DevTypeTheme.font(13)
        let enable = !NSFontManager.shared.traits(of: currentFont).contains(.italicFontMask)
        mutateSelectedAttributes { attrs in
            let font = (attrs[.font] as? NSFont) ?? DevTypeTheme.font(13)
            attrs[.font] = enable
                ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask)
                : NSFontManager.shared.convert(font, toNotHaveTrait: .italicFontMask)
        }
    }

    @objc private func richTextToggleUnderline(_ sender: Any?) {
        let current = (activeTextAttributes()[.underlineStyle] as? Int) ?? 0
        let enable = current == 0
        mutateSelectedAttributes { attrs in
            if enable {
                attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue
            } else {
                attrs.removeValue(forKey: .underlineStyle)
            }
        }
    }

    @objc private func richTextColorChanged(_ sender: NSColorWell) {
        let color = sender.color
        mutateSelectedAttributes { attrs in
            attrs[.foregroundColor] = color
        }
    }

    @objc private func richTextInsertLink(_ sender: Any?) {
        guard replacementView.isRichText else { return }
        let existingLink: String
        if let url = activeTextAttributes()[.link] as? URL {
            existingLink = url.absoluteString
        } else if let str = activeTextAttributes()[.link] as? String {
            existingLink = str
        } else {
            existingLink = ""
        }

        let alert = NSAlert()
        alert.messageText = loc.s("editor.richText.link.title")
        alert.informativeText = loc.s("editor.richText.link.message")
        alert.addButton(withTitle: loc.s("common.ok"))
        alert.addButton(withTitle: loc.s("common.cancel"))

        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "https://example.com"
        field.stringValue = existingLink
        alert.accessoryView = field

        let applyLink: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self, response == .alertFirstButtonReturn else { return }
            let raw = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if raw.isEmpty {
                self.mutateSelectedAttributes { attrs in
                    attrs.removeValue(forKey: .link)
                }
                return
            }
            guard let url = URL(string: raw),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https", "mailto"].contains(scheme) else {
                self.showError(self.loc.s("editor.richText.link.invalid"))
                return
            }
            let range = self.replacementView.selectedRange()
            if range.length == 0 {
                var attrs = self.replacementView.typingAttributes
                attrs[.link] = url
                let inserted = NSAttributedString(string: raw, attributes: attrs)
                if self.replacementView.shouldChangeText(in: range, replacementString: raw) {
                    self.replacementView.textStorage?.replaceCharacters(in: range, with: inserted)
                    self.replacementView.didChangeText()
                }
            } else {
                self.mutateSelectedAttributes { attrs in
                    attrs[.link] = url
                }
            }
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: applyLink)
        } else {
            applyLink(alert.runModal())
        }
    }

    @objc private func richTextInsertInlineImage(_ sender: Any?) {
        guard replacementView.isRichText else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.image]
        panel.prompt = loc.s("common.choose")
        guard let window = view.window else { return }
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.insertInlineImage(from: url)
        }
    }

    func insertInlineImage(from url: URL) {
        guard replacementView.isRichText, let storage = replacementView.textStorage else { return }
        do {
            let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
            let size = (attrs[.size] as? Int64) ?? 0
            guard size > 0, size <= 10 * 1024 * 1024 else {
                showError(loc.s("editor.richText.inlineImage.failed"))
                return
            }
            let data = try Data(contentsOf: url)
            guard NSImage(data: data) != nil else {
                showError(loc.s("editor.richText.inlineImage.failed"))
                return
            }
            let wrapper = FileWrapper(regularFileWithContents: data)
            wrapper.preferredFilename = url.lastPathComponent
            let attachment = NSTextAttachment(fileWrapper: wrapper)
            let attachmentString = NSAttributedString(attachment: attachment)

            let range = replacementView.selectedRange()
            let placeholderString = String(UnicodeScalar(NSTextAttachment.character)!)
            guard replacementView.shouldChangeText(in: range, replacementString: placeholderString) else { return }
            storage.replaceCharacters(in: range, with: attachmentString)
            replacementView.setSelectedRange(NSRange(location: range.location + 1, length: 0))
            replacementView.didChangeText()
        } catch {
            showError(loc.s("editor.richText.inlineImage.failed"))
        }
    }
}
