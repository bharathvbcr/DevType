import AppKit
import ExpanderEngine

enum RichFormatShortcut {
    case bold
    case italic
    case underline
    case link
}

extension SnippetEditorController {

    static let richFormatBarHeight: CGFloat = 28
    static let richFontSizes: [CGFloat] = [11, 12, 13, 14, 16, 18, 24]

    // MARK: - Formatting Toolbar Construction

    func makeFormattingToolbar() -> NSView {
        let bar = NSView()
        bar.translatesAutoresizingMaskIntoConstraints = false

        let bold = makeFormatIconButton(
            symbol: "bold",
            accessibilityLabel: loc.s("editor.format.bold"),
            toolTip: "\(loc.s("editor.format.bold")) (⌘B)",
            action: #selector(toggleBold(_:))
        )
        let italic = makeFormatIconButton(
            symbol: "italic",
            accessibilityLabel: loc.s("editor.format.italic"),
            toolTip: "\(loc.s("editor.format.italic")) (⌘I)",
            action: #selector(toggleItalic(_:))
        )
        let underline = makeFormatIconButton(
            symbol: "underline",
            accessibilityLabel: loc.s("editor.format.underline"),
            toolTip: "\(loc.s("editor.format.underline")) (⌘U)",
            action: #selector(toggleUnderline(_:))
        )

        let sizePopup = NSPopUpButton()
        sizePopup.translatesAutoresizingMaskIntoConstraints = false
        sizePopup.controlSize = .small
        sizePopup.font = DevTypeTheme.font(11, .medium)
        sizePopup.setAccessibilityLabel(loc.s("editor.format.fontSize"))
        sizePopup.toolTip = loc.s("editor.format.fontSize")
        let sizeMenu = NSMenu()
        for pt in Self.richFontSizes {
            let item = NSMenuItem(title: "\(Int(pt)) pt", action: nil, keyEquivalent: "")
            item.representedObject = pt
            sizeMenu.addItem(item)
        }
        sizePopup.menu = sizeMenu
        if let defaultIdx = Self.richFontSizes.firstIndex(of: 13) {
            sizePopup.selectItem(at: defaultIdx)
        }
        sizePopup.target = self
        sizePopup.action = #selector(fontSizeChanged(_:))

        let colorWell = NSColorWell()
        colorWell.translatesAutoresizingMaskIntoConstraints = false
        colorWell.colorWellStyle = .minimal
        colorWell.color = DevTypeTheme.textPrimary
        colorWell.toolTip = loc.s("editor.format.color")
        colorWell.setAccessibilityLabel(loc.s("editor.format.color"))
        colorWell.target = self
        colorWell.action = #selector(textColorChanged(_:))

        let link = makeFormatIconButton(
            symbol: "link",
            accessibilityLabel: loc.s("editor.format.link"),
            toolTip: "\(loc.s("editor.format.link")) (⌘K)",
            action: #selector(insertLink(_:))
        )

        boldButton = bold
        italicButton = italic
        underlineButton = underline
        fontSizePopup = sizePopup
        self.colorWell = colorWell
        linkButton = link

        let stack = NSStackView(views: [bold, italic, underline, sizePopup, colorWell, link])
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 4
        stack.setCustomSpacing(8, after: underline)
        stack.setCustomSpacing(6, after: sizePopup)
        stack.setCustomSpacing(6, after: colorWell)
        stack.translatesAutoresizingMaskIntoConstraints = false
        bar.addSubview(stack)

        NSLayoutConstraint.activate([
            bold.widthAnchor.constraint(equalToConstant: 24),
            bold.heightAnchor.constraint(equalToConstant: 22),
            italic.widthAnchor.constraint(equalToConstant: 24),
            italic.heightAnchor.constraint(equalToConstant: 22),
            underline.widthAnchor.constraint(equalToConstant: 24),
            underline.heightAnchor.constraint(equalToConstant: 22),
            sizePopup.widthAnchor.constraint(equalToConstant: 62),
            colorWell.widthAnchor.constraint(equalToConstant: 28),
            colorWell.heightAnchor.constraint(equalToConstant: 20),
            link.widthAnchor.constraint(equalToConstant: 24),
            link.heightAnchor.constraint(equalToConstant: 22),

            stack.leadingAnchor.constraint(equalTo: bar.leadingAnchor, constant: 8),
            stack.centerYAnchor.constraint(equalTo: bar.centerYAnchor),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: bar.trailingAnchor, constant: -8)
        ])

        return bar
    }

    private func makeFormatIconButton(
        symbol: String,
        accessibilityLabel: String,
        toolTip: String,
        action: Selector
    ) -> NSButton {
        let button = NSButton()
        button.translatesAutoresizingMaskIntoConstraints = false
        button.isBordered = false
        button.wantsLayer = true
        button.layer?.cornerRadius = 5
        button.layer?.backgroundColor = NSColor.clear.cgColor
        button.image = DevTypeTheme.tintedSymbol(symbol, size: 11.5, weight: .semibold, color: DevTypeTheme.textPrimary)
        button.imagePosition = .imageOnly
        button.toolTip = toolTip
        button.setAccessibilityLabel(accessibilityLabel)
        button.target = self
        button.action = action
        return button
    }

    // MARK: - Rich / Plain Mode Switching

    func applyRichTextMode(preserveExistingAttributes: Bool) {
        let isPlain = plainChip?.isOn ?? true
        replacementView.isRichText = !isPlain
        replacementView.importsGraphics = false
        replacementView.usesFontPanel = !isPlain
        replacementView.allowsUndo = true

        formattingBar?.isHidden = isPlain
        formattingBarRule?.isHidden = isPlain
        formattingBarHeightConstraint?.constant = isPlain ? 0 : Self.richFormatBarHeight
        formattingBarRuleHeightConstraint?.constant = isPlain ? 0 : 1

        if isPlain {
            let plainFont = DevTypeTheme.mono(12.5)
            let plainAttrs: [NSAttributedString.Key: Any] = [
                .font: plainFont,
                .foregroundColor: DevTypeTheme.textPrimary
            ]
            replacementView.font = plainFont
            replacementView.textColor = DevTypeTheme.textPrimary
            replacementView.typingAttributes = plainAttrs
            if let storage = replacementView.textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.setAttributes(plainAttrs, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
        } else if !preserveExistingAttributes {
            let richFont = RichTextCodec.defaultFont
            let richAttrs: [NSAttributedString.Key: Any] = [
                .font: richFont,
                .foregroundColor: DevTypeTheme.textPrimary
            ]
            replacementView.typingAttributes = richAttrs
            if let storage = replacementView.textStorage, storage.length > 0 {
                storage.beginEditing()
                storage.setAttributes(richAttrs, range: NSRange(location: 0, length: storage.length))
                storage.endEditing()
            }
        } else {
            if replacementView.typingAttributes[.font] == nil {
                replacementView.typingAttributes[.font] = RichTextCodec.defaultFont
            }
            if replacementView.typingAttributes[.foregroundColor] == nil {
                replacementView.typingAttributes[.foregroundColor] = DevTypeTheme.textPrimary
            }
        }

        if isViewLoaded {
            view.layoutSubtreeIfNeeded()
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    // MARK: - Keyboard Shortcut Dispatch

    func handleRichFormatShortcut(_ shortcut: RichFormatShortcut) -> Bool {
        guard !(plainChip?.isOn ?? true), replacementView.isRichText else { return false }
        switch shortcut {
        case .bold:
            toggleBold(nil)
        case .italic:
            toggleItalic(nil)
        case .underline:
            toggleUnderline(nil)
        case .link:
            insertLink(nil)
        }
        return true
    }

    // MARK: - Formatting Actions

    @objc func toggleBold(_ sender: Any?) {
        toggleFontTrait(.boldFontMask)
    }

    @objc func toggleItalic(_ sender: Any?) {
        toggleFontTrait(.italicFontMask)
    }

    @objc func toggleUnderline(_ sender: Any?) {
        guard replacementView.isRichText else { return }
        let selected = replacementView.selectedRange()
        let currentlyUnderlined = isSelectionUnderlined()
        let nextValue: Int? = currentlyUnderlined ? nil : NSUnderlineStyle.single.rawValue

        if selected.length > 0, let storage = replacementView.textStorage {
            storage.beginEditing()
            if let nextValue {
                storage.addAttribute(.underlineStyle, value: nextValue, range: selected)
            } else {
                storage.removeAttribute(.underlineStyle, range: selected)
            }
            storage.endEditing()
            replacementView.didChangeText()
        } else {
            var typing = replacementView.typingAttributes
            if let nextValue {
                typing[.underlineStyle] = nextValue
            } else {
                typing.removeValue(forKey: .underlineStyle)
            }
            replacementView.typingAttributes = typing
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    @objc func fontSizeChanged(_ sender: NSPopUpButton) {
        guard replacementView.isRichText,
              let size = sender.selectedItem?.representedObject as? CGFloat else { return }
        let selected = replacementView.selectedRange()
        if selected.length > 0, let storage = replacementView.textStorage {
            storage.beginEditing()
            storage.enumerateAttribute(.font, in: selected, options: []) { value, range, _ in
                let base = (value as? NSFont) ?? RichTextCodec.defaultFont
                let resized = NSFontManager.shared.convert(base, toSize: size)
                storage.addAttribute(.font, value: resized, range: range)
            }
            storage.endEditing()
            replacementView.didChangeText()
        } else {
            var typing = replacementView.typingAttributes
            let base = (typing[.font] as? NSFont) ?? RichTextCodec.defaultFont
            typing[.font] = NSFontManager.shared.convert(base, toSize: size)
            replacementView.typingAttributes = typing
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    @objc func textColorChanged(_ sender: NSColorWell) {
        guard replacementView.isRichText else { return }
        let color = sender.color
        let selected = replacementView.selectedRange()
        if selected.length > 0, let storage = replacementView.textStorage {
            storage.beginEditing()
            storage.addAttribute(.foregroundColor, value: color, range: selected)
            storage.endEditing()
            replacementView.didChangeText()
        } else {
            var typing = replacementView.typingAttributes
            typing[.foregroundColor] = color
            replacementView.typingAttributes = typing
        }
        refreshPreview()
    }

    @objc func insertLink(_ sender: Any?) {
        guard replacementView.isRichText else { return }
        let selected = replacementView.selectedRange()
        let existingURL = currentLinkURL(at: selected)?.absoluteString ?? ""

        let alert = NSAlert()
        alert.messageText = loc.s("editor.format.link.title")
        alert.informativeText = loc.s("editor.format.link.prompt")
        alert.alertStyle = .informational
        alert.addButton(withTitle: loc.s("common.ok"))
        alert.addButton(withTitle: loc.s("common.cancel"))
        if !existingURL.isEmpty {
            alert.addButton(withTitle: loc.s("editor.format.link.remove"))
        }

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        input.placeholderString = "https://example.com"
        input.stringValue = existingURL
        alert.accessoryView = input

        let applyResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return }
            if response == .alertFirstButtonReturn {
                let raw = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
                self.applyLink(rawURL: raw, to: selected)
            } else if response == .alertThirdButtonReturn {
                self.removeLink(in: selected)
            }
            self.view.window?.makeFirstResponder(self.replacementView)
        }

        if let window = view.window {
            alert.beginSheetModal(for: window, completionHandler: applyResponse)
        } else {
            applyResponse(alert.runModal())
        }
    }

    func applyLink(rawURL: String, to range: NSRange) {
        guard replacementView.isRichText else { return }
        let normalized = rawURL.contains("://") || rawURL.lowercased().hasPrefix("mailto:")
            ? rawURL
            : "https://\(rawURL)"
        guard let url = RichTextCodec.safeLinkURL(from: normalized) else { return }

        guard let storage = replacementView.textStorage else { return }
        if range.length > 0 {
            storage.beginEditing()
            storage.addAttribute(.link, value: url, range: range)
            storage.endEditing()
            replacementView.didChangeText()
        } else {
            var attrs = replacementView.typingAttributes
            if attrs[.font] == nil { attrs[.font] = RichTextCodec.defaultFont }
            attrs[.link] = url
            let inserted = NSAttributedString(string: url.absoluteString, attributes: attrs)
            let safeLocation = min(range.location, storage.length)
            storage.beginEditing()
            storage.insert(inserted, at: safeLocation)
            storage.endEditing()
            replacementView.setSelectedRange(NSRange(location: safeLocation + inserted.length, length: 0))
            replacementView.didChangeText()
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    func removeLink(in range: NSRange) {
        guard replacementView.isRichText, let storage = replacementView.textStorage else { return }
        if range.length > 0 {
            storage.beginEditing()
            storage.removeAttribute(.link, range: range)
            storage.endEditing()
            replacementView.didChangeText()
        } else if range.location < storage.length {
            var effective = NSRange(location: 0, length: 0)
            if storage.attribute(.link, at: range.location, effectiveRange: &effective) != nil {
                storage.beginEditing()
                storage.removeAttribute(.link, range: effective)
                storage.endEditing()
                replacementView.didChangeText()
            }
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    // MARK: - Trait Helpers & Toolbar Sync

    private func toggleFontTrait(_ trait: NSFontTraitMask) {
        guard replacementView.isRichText else { return }
        let selected = replacementView.selectedRange()
        let hasTrait = selectionHasTrait(trait)
        let manager = NSFontManager.shared

        if selected.length > 0, let storage = replacementView.textStorage {
            storage.beginEditing()
            storage.enumerateAttribute(.font, in: selected, options: []) { value, range, _ in
                let current = (value as? NSFont) ?? RichTextCodec.defaultFont
                let converted = hasTrait
                    ? manager.convert(current, toNotHaveTrait: trait)
                    : manager.convert(current, toHaveTrait: trait)
                storage.addAttribute(.font, value: converted, range: range)
            }
            storage.endEditing()
            replacementView.didChangeText()
        } else {
            var typing = replacementView.typingAttributes
            let current = (typing[.font] as? NSFont) ?? RichTextCodec.defaultFont
            typing[.font] = hasTrait
                ? manager.convert(current, toNotHaveTrait: trait)
                : manager.convert(current, toHaveTrait: trait)
            replacementView.typingAttributes = typing
        }
        syncFormattingToolbarState()
        refreshPreview()
    }

    func syncFormattingToolbarState() {
        guard !(plainChip?.isOn ?? true) else { return }
        let activeBg = DevTypeTheme.accent.withAlphaComponent(0.28).cgColor
        let clearBg = NSColor.clear.cgColor

        boldButton?.layer?.backgroundColor = selectionHasTrait(.boldFontMask) ? activeBg : clearBg
        italicButton?.layer?.backgroundColor = selectionHasTrait(.italicFontMask) ? activeBg : clearBg
        underlineButton?.layer?.backgroundColor = isSelectionUnderlined() ? activeBg : clearBg
        linkButton?.layer?.backgroundColor = (currentLinkURL(at: replacementView.selectedRange()) != nil) ? activeBg : clearBg

        let font = currentFont()
        let closestIdx = Self.richFontSizes.enumerated().min(by: {
            abs($0.element - font.pointSize) < abs($1.element - font.pointSize)
        })?.offset
        if let closestIdx {
            fontSizePopup?.selectItem(at: closestIdx)
        }

        if let color = currentTextColor() {
            colorWell?.color = color
        }
    }

    private func currentAttributesForToolbar() -> [NSAttributedString.Key: Any] {
        let selected = replacementView.selectedRange()
        if selected.length > 0, let storage = replacementView.textStorage, selected.location < storage.length {
            return storage.attributes(at: selected.location, effectiveRange: nil)
        }
        return replacementView.typingAttributes
    }

    private func currentFont() -> NSFont {
        (currentAttributesForToolbar()[.font] as? NSFont) ?? RichTextCodec.defaultFont
    }

    private func currentTextColor() -> NSColor? {
        currentAttributesForToolbar()[.foregroundColor] as? NSColor
    }

    private func selectionHasTrait(_ trait: NSFontTraitMask) -> Bool {
        NSFontManager.shared.traitsOfFont(currentFont()).contains(trait)
    }

    private func isSelectionUnderlined() -> Bool {
        guard let style = currentAttributesForToolbar()[.underlineStyle] as? Int else { return false }
        return style != 0
    }

    private func currentLinkURL(at range: NSRange) -> URL? {
        guard let storage = replacementView.textStorage, storage.length > 0 else { return nil }
        let loc = min(range.location, storage.length - 1)
        let value = storage.attribute(.link, at: loc, effectiveRange: nil)
        if let url = value as? URL { return url }
        if let str = value as? String { return URL(string: str) }
        return nil
    }
}
