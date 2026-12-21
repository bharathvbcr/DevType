import AppKit
import ExpanderEngine

/// Typed model for a visual fill-in pill inside `SnippetEditorSheet`.
enum FillInTokenKind: Equatable {
    case fillText(name: String, defaultValue: String)
    case fillArea(name: String, defaultValue: String)
    case fillPopup(name: String, options: [String], defaultValue: String)
    case fillPart(name: String, defaultOn: Bool, content: String)

    var symbolName: String {
        switch self {
        case .fillText: return "character.cursor.ibeam"
        case .fillArea: return "text.alignleft"
        case .fillPopup: return "chevron.up.chevron.down"
        case .fillPart: return "switch.2"
        }
    }

    var fullDisplayName: String {
        let name: String
        let fallback: String
        switch self {
        case .fillText(let n, _):
            name = n
            fallback = "Text"
        case .fillArea(let n, _):
            name = n
            fallback = "Area"
        case .fillPopup(let n, _, _):
            name = n
            fallback = "Popup"
        case .fillPart(let n, _, _):
            name = n
            fallback = "Optional"
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    var displayLabel: String {
        let label = fullDisplayName
        return label.count > 24 ? String(label.prefix(23)) + "…" : label
    }

    func accessibilityTypeName(loc: LocalizationManager = .shared) -> String {
        switch self {
        case .fillText: return loc.s("fillin.inspector.text")
        case .fillArea: return loc.s("fillin.inspector.area")
        case .fillPopup: return loc.s("fillin.inspector.popup")
        case .fillPart: return loc.s("fillin.inspector.part")
        }
    }

    func accessibilityValueSummary(loc: LocalizationManager = .shared) -> String {
        switch self {
        case .fillText(_, let defaultValue), .fillArea(_, let defaultValue):
            return defaultValue
        case .fillPopup(_, let options, let defaultValue):
            if !defaultValue.isEmpty {
                return defaultValue
            }
            return options.joined(separator: ", ")
        case .fillPart(_, let defaultOn, let content):
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            if defaultOn {
                return trimmed.isEmpty
                    ? loc.s("fillin.inspector.includeByDefault")
                    : "\(loc.s("fillin.inspector.includeByDefault")): \(trimmed)"
            }
            return trimmed
        }
    }

    /// Regenerates standard `%fill...%` syntax via `FillInBuilder`.
    func buildMacro() throws -> String {
        switch self {
        case .fillText(let name, let defaultValue):
            return FillInBuilder.fillText(name: name, defaultValue: defaultValue)
        case .fillArea(let name, let defaultValue):
            return FillInBuilder.fillArea(name: name, defaultValue: defaultValue)
        case .fillPopup(let name, let options, let defaultValue):
            return FillInBuilder.fillPopup(name: name, options: options, defaultValue: defaultValue)
        case .fillPart(let name, let defaultOn, let content):
            return try FillInBuilder.fillPart(name: name, includeByDefault: defaultOn, content: content)
        }
    }
}

/// Custom `NSTextAttachment` carrying a fill-in macro token and its exact serialized form.
final class FillInTokenAttachment: NSTextAttachment {
    let token: FillInTokenKind
    let rawMacro: String

    var pillCell: FillInPillAttachmentCell? {
        attachmentCell as? FillInPillAttachmentCell
    }

    init(token: FillInTokenKind, rawMacro: String, loc: LocalizationManager = .shared) {
        self.token = token
        self.rawMacro = rawMacro
        super.init(data: nil, ofType: nil)
        self.attachmentCell = FillInPillAttachmentCell(token: token, loc: loc)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// Renders a compact Crimson Glass tinted pill showing the fill-in type icon and field name.
final class FillInPillAttachmentCell: NSTextAttachmentCell, ThemeReactive {
    let token: FillInTokenKind
    private let loc: LocalizationManager
    private(set) var currentSnapshot: ThemeSnapshot
    var onAccessibilityPress: (() -> Bool)?
    var onThemeDidChange: (() -> Void)?

    var pillFont: NSFont {
        currentSnapshot.font(for: .caption, weight: .semibold)
    }

    var horizontalPadding: CGFloat {
        currentSnapshot.scaled(7)
    }

    var iconSize: CGFloat {
        currentSnapshot.scaled(11)
    }

    var iconGap: CGFloat {
        currentSnapshot.scaled(4)
    }

    var pillHeight: CGFloat {
        let lineHeight = ceil(pillFont.ascender - pillFont.descender)
        return max(currentSnapshot.scaled(20), lineHeight + currentSnapshot.scaled(6))
    }

    var pillBorderWidth: CGFloat {
        currentSnapshot.borderWidth
    }

    var pillFillColor: NSColor {
        DevTypeTheme.accent.withAlphaComponent(currentSnapshot.increaseContrast ? 0.22 : 0.16)
    }

    var pillStrokeColor: NSColor {
        DevTypeTheme.accent.withAlphaComponent(currentSnapshot.increaseContrast ? 0.72 : 0.45)
    }

    init(token: FillInTokenKind, loc: LocalizationManager = .shared) {
        self.token = token
        self.loc = loc
        self.currentSnapshot = ThemeEngine.currentSnapshot
        super.init(textCell: token.displayLabel)
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        currentSnapshot = snapshot
        onThemeDidChange?()
    }

    override func cellSize() -> NSSize {
        let label = token.displayLabel as NSString
        let textWidth = ceil(label.size(withAttributes: [.font: pillFont]).width)
        let totalWidth = horizontalPadding + iconSize + iconGap + textWidth + horizontalPadding
        return NSSize(width: max(totalWidth, currentSnapshot.scaled(44)), height: pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        let scaledOffset = (4.5 * currentSnapshot.textScale * 2).rounded() / 2
        return NSPoint(x: 0, y: -scaledOffset)
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let drawBlock = {
            let strokeInset = max(1, self.pillBorderWidth / 2)
            let insetRect = cellFrame.insetBy(dx: strokeInset, dy: strokeInset)
            let cornerRadius = max(5, self.currentSnapshot.scaled(5))
            let path = NSBezierPath(roundedRect: insetRect, xRadius: cornerRadius, yRadius: cornerRadius)

            self.pillFillColor.setFill()
            path.fill()

            self.pillStrokeColor.setStroke()
            path.lineWidth = self.pillBorderWidth
            path.stroke()

            var textX = insetRect.minX + self.horizontalPadding
            if let symbol = DevTypeTheme.tintedSymbol(
                self.token.symbolName,
                size: self.iconSize,
                weight: .medium,
                color: DevTypeTheme.accentBright
            ) {
                let iconY = insetRect.midY - self.iconSize / 2
                let iconRect = NSRect(x: textX, y: iconY, width: self.iconSize, height: self.iconSize)
                symbol.draw(in: iconRect)
                textX += self.iconSize + self.iconGap
            }

            let label = self.token.displayLabel as NSString
            let attrs: [NSAttributedString.Key: Any] = [
                .font: self.pillFont,
                .foregroundColor: DevTypeTheme.textPrimary
            ]
            let textSize = label.size(withAttributes: attrs)
            let textY = insetRect.midY - textSize.height / 2
            let textRect = NSRect(
                x: textX,
                y: textY,
                width: max(0, insetRect.maxX - self.horizontalPadding - textX),
                height: textSize.height
            )
            label.draw(in: textRect, withAttributes: attrs)
        }

        if let controlView {
            controlView.dtPerformWithEffectiveAppearance(drawBlock)
        } else {
            drawBlock()
        }
    }

    // MARK: - Accessibility

    override func isAccessibilityElement() -> Bool {
        true
    }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .button
    }

    override func accessibilityLabel() -> String? {
        "\(token.fullDisplayName), \(token.accessibilityTypeName(loc: loc))"
    }

    override func accessibilityValue() -> Any? {
        token.accessibilityValueSummary(loc: loc)
    }

    override func accessibilityHelp() -> String? {
        loc.s("fillin.pill.accessibilityHelp")
    }

    override func accessibilityPerformPress() -> Bool {
        if let onAccessibilityPress, onAccessibilityPress() {
            return true
        }
        if let textView = controlView as? FillInEditorTextView {
            return textView.activatePill(for: self)
        }
        return false
    }
}

/// Lossless codec between raw `%fill...%` snippet text and attributed strings with pill attachments.
enum FillInTokenCodec {
    private static let fillPrefixes = ["%filltext:", "%fillarea:", "%fillpopup:", "%fillpart:"]

    static func attributedString(
        from rawText: String,
        baseAttributes: [NSAttributedString.Key: Any]
    ) -> NSAttributedString {
        guard rawText.contains("%fill") else {
            return NSAttributedString(string: rawText, attributes: baseAttributes)
        }

        let output = NSMutableAttributedString()
        var plainBuffer = ""
        var index = rawText.startIndex

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            output.append(NSAttributedString(string: plainBuffer, attributes: baseAttributes))
            plainBuffer = ""
        }

        while index < rawText.endIndex {
            guard rawText[index] == "%" else {
                plainBuffer.append(rawText[index])
                index = rawText.index(after: index)
                continue
            }

            let rest = rawText[index...]
            if let matched = scanFillInSpan(in: rest) {
                flushPlain()
                let attachment = FillInTokenAttachment(token: matched.token, rawMacro: matched.rawMacro)
                let pillAttr = NSMutableAttributedString(attachment: attachment)
                pillAttr.addAttributes(baseAttributes, range: NSRange(location: 0, length: pillAttr.length))
                output.append(pillAttr)
                index = rawText.index(index, offsetBy: matched.consumed)
                continue
            }

            plainBuffer.append(rawText[index])
            index = rawText.index(after: index)
        }

        flushPlain()
        return output
    }

    static func serialize(_ attributedString: NSAttributedString, range: NSRange? = nil) -> String {
        let fullRange = NSRange(location: 0, length: attributedString.length)
        let targetRange = range.map { NSIntersectionRange($0, fullRange) } ?? fullRange
        guard targetRange.length > 0 else { return "" }

        let nsString = attributedString.string as NSString
        var result = ""
        attributedString.enumerateAttribute(.attachment, in: targetRange, options: []) { value, subrange, _ in
            if let attachment = value as? FillInTokenAttachment {
                result += attachment.rawMacro
            } else {
                result += nsString.substring(with: subrange)
            }
        }
        return result
    }

    static func containsFillInAttachments(_ attributedString: NSAttributedString) -> Bool {
        var found = false
        let range = NSRange(location: 0, length: attributedString.length)
        attributedString.enumerateAttribute(.attachment, in: range, options: []) { value, _, stop in
            if value is FillInTokenAttachment {
                found = true
                stop.pointee = true
            }
        }
        return found
    }

    // MARK: - Span scanning

    private struct MatchedSpan {
        let token: FillInTokenKind
        let rawMacro: String
        let consumed: Int
    }

    private static func scanFillInSpan(in rest: Substring) -> MatchedSpan? {
        for prefix in fillPrefixes {
            guard rest.hasPrefix(prefix) else { continue }
            let bodyStart = rest.index(rest.startIndex, offsetBy: prefix.count)
            guard let headerEnd = scanMacroEnd(in: rest, from: bodyStart) else { return nil }
            let headerSlice = String(rest[rest.startIndex..<headerEnd])
            let parsedTokens = MacroParser.parse(headerSlice)
            guard parsedTokens.count == 1, let first = parsedTokens.first else { return nil }

            switch first {
            case .fillText(let name, let def):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillText(name: name, defaultValue: def),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillArea(let name, let def):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillArea(name: name, defaultValue: def),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillPopup(let name, let options, let def):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillPopup(name: name, options: options, defaultValue: def),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillPartStart(let name, let defaultOn):
                // Match balanced %fillpart:...% ... %fillpartend% without corrupting nested sections.
                guard let endRange = rest[headerEnd...].range(of: "%fillpartend%") else { return nil }
                let innerContent = String(rest[headerEnd..<endRange.lowerBound])
                guard FillInBuilder.contentIsRepresentable(innerContent) else { return nil }
                let rawMacro = String(rest[rest.startIndex..<endRange.upperBound])
                let consumed = rest.distance(from: rest.startIndex, to: endRange.upperBound)
                return MatchedSpan(
                    token: .fillPart(name: name, defaultOn: defaultOn, content: innerContent),
                    rawMacro: rawMacro,
                    consumed: consumed
                )
            default:
                return nil
            }
        }
        return nil
    }

    /// Scans to the index immediately after the closing unescaped `%` (mirroring `MacroParser.scanBody`).
    private static func scanMacroEnd(in rest: Substring, from bodyStart: Substring.Index) -> Substring.Index? {
        var idx = bodyStart
        while idx < rest.endIndex {
            if rest[idx] == "%" {
                let next = rest.index(after: idx)
                if next < rest.endIndex, rest[next] == "%" {
                    idx = rest.index(after: next)
                    continue
                }
                return next
            }
            idx = rest.index(after: idx)
        }
        if let legacy = rest[bodyStart...].firstIndex(of: "%") {
            return rest.index(after: legacy)
        }
        return nil
    }
}

/// Replacement text view that renders `%fill...%` macros as clickable visual pills while
/// preserving exact `%fill...%` serialization on save, copy, cut, paste, and undo/redo.
final class FillInEditorTextView: NSTextView, ThemeReactive {
    var onPillClicked: ((FillInTokenAttachment, Int, NSRect) -> Void)?
    var onEditPillAtCaret: (() -> Bool)?
    var loc: LocalizationManager = .shared
    private var currentSnapshot: ThemeSnapshot = ThemeEngine.currentSnapshot

    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        ThemeEngine.shared.register(self)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        ThemeEngine.shared.register(self)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Returns `true` when `event` is the keyboard shortcut (`⌘⇧E`) to edit a fill-in pill at the caret.
    static func isEditPillShortcut(_ event: NSEvent) -> Bool {
        guard event.type == .keyDown else { return false }
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard modifiers == [.command, .shift] else { return false }
        return event.charactersIgnoringModifiers?.lowercased() == "e"
    }

    var defaultTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: currentSnapshot.font(for: .callout, family: .monospaced),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        currentSnapshot = snapshot
        let attrs = defaultTypingAttributes
        font = attrs[.font] as? NSFont
        textColor = DevTypeTheme.textPrimary
        typingAttributes = attrs
        if let storage = textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttributes(attrs, range: fullRange)
            storage.endEditing()
            layoutManager?.invalidateLayout(forCharacterRange: fullRange, actualCharacterRange: nil)
            layoutManager?.invalidateDisplay(forCharacterRange: fullRange)
        }
        needsDisplay = true
    }

    var serializedReplacementText: String {
        FillInTokenCodec.serialize(attributedString())
    }

    func setSerializedReplacementText(_ text: String) {
        let attributed = FillInTokenCodec.attributedString(from: text, baseAttributes: defaultTypingAttributes)
        textStorage?.setAttributedString(attributed)
        typingAttributes = defaultTypingAttributes
        wirePillAttachmentCallbacks()
    }

    func insertSerializedText(_ text: String, replacementRange: NSRange) {
        let attributed = FillInTokenCodec.attributedString(from: text, baseAttributes: defaultTypingAttributes)
        let targetRange = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        guard shouldChangeText(in: targetRange, replacementString: attributed.string) else { return }
        textStorage?.replaceCharacters(in: targetRange, with: attributed)
        typingAttributes = defaultTypingAttributes
        wirePillAttachmentCallbacks()
        didChangeText()
        let end = min(targetRange.location + attributed.length, (string as NSString).length)
        setSelectedRange(NSRange(location: end, length: 0))
    }

    func replacePill(at characterIndex: Int, with attachment: FillInTokenAttachment) {
        guard let storage = textStorage, characterIndex >= 0, characterIndex < storage.length else { return }
        let range = NSRange(location: characterIndex, length: 1)
        let replacement = NSMutableAttributedString(attachment: attachment)
        replacement.addAttributes(defaultTypingAttributes, range: NSRange(location: 0, length: replacement.length))
        guard shouldChangeText(in: range, replacementString: replacement.string) else { return }
        storage.replaceCharacters(in: range, with: replacement)
        typingAttributes = defaultTypingAttributes
        wirePillAttachmentCallbacks()
        didChangeText()
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        if let raw = string as? String, raw.contains("%fill") {
            let attributed = FillInTokenCodec.attributedString(from: raw, baseAttributes: defaultTypingAttributes)
            if FillInTokenCodec.containsFillInAttachments(attributed) {
                insertSerializedText(raw, replacementRange: replacementRange)
                return
            }
        }
        super.insertText(string, replacementRange: replacementRange)
    }

    override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
        let range = selectedRange()
        guard range.length > 0 else { return false }
        let serialized = FillInTokenCodec.serialize(attributedString(), range: range)
        pboard.declareTypes([.string], owner: nil)
        return pboard.setString(serialized, forType: .string)
    }

    override func paste(_ sender: Any?) {
        pasteFromPasteboard()
    }

    override func pasteAsPlainText(_ sender: Any?) {
        pasteFromPasteboard()
    }

    private func pasteFromPasteboard() {
        guard let pasted = NSPasteboard.general.string(forType: .string) else { return }
        insertSerializedText(pasted, replacementRange: selectedRange())
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let isFocused = window == nil || window?.firstResponder === self
        if isFocused,
           Self.isEditPillShortcut(event),
           presentFillInPillInspectorAtCaret() {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if Self.isEditPillShortcut(event), presentFillInPillInspectorAtCaret() {
            return
        }
        super.keyDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if let hit = pillHit(atWindowPoint: event.locationInWindow) {
            onPillClicked?(hit.attachment, hit.characterIndex, hit.rect)
            return
        }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let baseMenu = super.menu(for: event) ?? NSMenu()
        let hit = pillHit(atWindowPoint: event.locationInWindow) ?? pillTouchingCaret()
        if let hit {
            let item = NSMenuItem(
                title: loc.s("fillin.builder.editTitle"),
                action: #selector(editPillFromContextMenu(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = NSNumber(value: hit.characterIndex)
            baseMenu.insertItem(.separator(), at: 0)
            baseMenu.insertItem(item, at: 0)
        }
        return baseMenu
    }

    @objc private func editPillFromContextMenu(_ sender: NSMenuItem) {
        if let indexNumber = sender.representedObject as? NSNumber {
            let index = indexNumber.intValue
            if activatePill(atCharacterIndex: index) {
                return
            }
        }
        _ = presentFillInPillInspectorAtCaret()
    }

    /// Opens the pill inspector for the fill-in pill touching the current caret or selection.
    @discardableResult
    func presentFillInPillInspectorAtCaret() -> Bool {
        if let onEditPillAtCaret, onEditPillAtCaret() {
            return true
        }
        guard let hit = pillTouchingCaret() else { return false }
        onPillClicked?(hit.attachment, hit.characterIndex, hit.rect)
        return onPillClicked != nil
    }

    /// Opens the pill inspector for the attachment owning `cell` (invoked by VoiceOver press).
    @discardableResult
    func activatePill(for cell: FillInPillAttachmentCell) -> Bool {
        guard let storage = textStorage, storage.length > 0 else { return false }
        var matchedIndex: Int?
        let range = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, subrange, stop in
            if let attachment = value as? FillInTokenAttachment, attachment.pillCell === cell {
                matchedIndex = subrange.location
                stop.pointee = true
            }
        }
        guard let index = matchedIndex else { return false }
        return activatePill(atCharacterIndex: index)
    }

    @discardableResult
    private func activatePill(atCharacterIndex index: Int) -> Bool {
        guard let storage = textStorage,
              index >= 0,
              index < storage.length,
              let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? FillInTokenAttachment
        else {
            return false
        }
        if let onPillClicked {
            onPillClicked(attachment, index, pillRect(atCharacterIndex: index))
            return true
        }
        if let onEditPillAtCaret {
            setSelectedRange(NSRange(location: index, length: 0))
            return onEditPillAtCaret()
        }
        return false
    }

    private func wirePillAttachmentCallbacks() {
        guard let storage = textStorage, storage.length > 0 else { return }
        let range = NSRange(location: 0, length: storage.length)
        storage.enumerateAttribute(.attachment, in: range, options: []) { value, _, _ in
            guard let attachment = value as? FillInTokenAttachment,
                  let cell = attachment.pillCell
            else {
                return
            }
            cell.onAccessibilityPress = { [weak self, weak cell] in
                guard let self, let cell else { return false }
                return self.activatePill(for: cell)
            }
            cell.onThemeDidChange = { [weak self] in
                guard let self, let storage = self.textStorage, storage.length > 0 else { return }
                let fullRange = NSRange(location: 0, length: storage.length)
                self.layoutManager?.invalidateLayout(forCharacterRange: fullRange, actualCharacterRange: nil)
                self.layoutManager?.invalidateDisplay(forCharacterRange: fullRange)
                self.needsDisplay = true
            }
        }
    }

    private func pillTouchingCaret() -> (attachment: FillInTokenAttachment, characterIndex: Int, rect: NSRect)? {
        guard let storage = textStorage, storage.length > 0 else { return nil }
        let selection = selectedRange()
        var candidates: [Int] = []
        if selection.location < storage.length {
            candidates.append(selection.location)
        }
        if selection.location > 0, selection.location - 1 < storage.length {
            candidates.append(selection.location - 1)
        }
        if selection.length > 0 {
            let end = min(NSMaxRange(selection), storage.length)
            for idx in selection.location..<end where !candidates.contains(idx) {
                candidates.append(idx)
            }
        }
        for index in candidates {
            if let attachment = storage.attribute(.attachment, at: index, effectiveRange: nil) as? FillInTokenAttachment {
                return (attachment, index, pillRect(atCharacterIndex: index))
            }
        }
        return nil
    }

    private func pillRect(atCharacterIndex charIndex: Int) -> NSRect {
        guard let layoutManager, let textContainer else {
            return bounds
        }
        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: charIndex, length: 1),
            actualCharacterRange: nil
        )
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        rect.origin.x += textContainerOrigin.x
        rect.origin.y += textContainerOrigin.y
        return rect.isEmpty ? bounds : rect
    }

    private func pillHit(atWindowPoint windowPoint: NSPoint) -> (attachment: FillInTokenAttachment, characterIndex: Int, rect: NSRect)? {
        guard let layoutManager, let textContainer, let storage = textStorage, storage.length > 0 else {
            return nil
        }
        let viewPoint = convert(windowPoint, from: nil)
        let containerPoint = NSPoint(
            x: viewPoint.x - textContainerOrigin.x,
            y: viewPoint.y - textContainerOrigin.y
        )
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < storage.length,
              let attachment = storage.attribute(.attachment, at: charIndex, effectiveRange: nil) as? FillInTokenAttachment
        else {
            return nil
        }
        var glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        glyphRect.origin.x += textContainerOrigin.x
        glyphRect.origin.y += textContainerOrigin.y
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(viewPoint) else { return nil }
        return (attachment, charIndex, glyphRect)
    }
}
