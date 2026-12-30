import AppKit
import ExpanderEngine

/// Typed model for a visual fill-in pill inside `SnippetEditorSheet`.
enum FillInTokenKind: Equatable {
    case fillText(name: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillArea(name: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillPopup(name: String, options: [String], defaultValue: String, rememberLastValue: Bool = false)
    case fillDate(name: String, format: String, defaultValue: String, rememberLastValue: Bool = false)
    case fillPart(name: String, defaultOn: Bool, content: String, rememberLastValue: Bool = false)

    var rememberLastValue: Bool {
        switch self {
        case .fillText(_, _, let remember),
             .fillArea(_, _, let remember),
             .fillPopup(_, _, _, let remember),
             .fillDate(_, _, _, let remember),
             .fillPart(_, _, _, let remember):
            return remember
        }
    }

    var symbolName: String {
        switch self {
        case .fillText: return "character.cursor.ibeam"
        case .fillArea: return "text.alignleft"
        case .fillPopup: return "chevron.up.chevron.down"
        case .fillDate: return "calendar"
        case .fillPart: return "switch.2"
        }
    }

    var rawName: String {
        switch self {
        case .fillText(let name, _, _),
             .fillArea(let name, _, _),
             .fillPopup(let name, _, _, _),
             .fillDate(let name, _, _, _),
             .fillPart(let name, _, _, _):
            return name
        }
    }

    /// Untruncated field name (falling back to the fill-in kind label when empty).
    var fieldName: String {
        let fallback: String
        switch self {
        case .fillText:
            fallback = "Text"
        case .fillArea:
            fallback = "Area"
        case .fillPopup:
            fallback = "Popup"
        case .fillDate:
            fallback = "Date"
        case .fillPart:
            fallback = "Optional"
        }
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallback : trimmed
    }

    var displayLabel: String {
        let label = fieldName
        return label.count > 24 ? String(label.prefix(23)) + "…" : label
    }

    func localizedTypeName(using loc: LocalizationManager = .shared) -> String {
        switch self {
        case .fillText: return loc.s("fillin.inspector.text")
        case .fillArea: return loc.s("fillin.inspector.area")
        case .fillPopup: return loc.s("fillin.inspector.popup")
        case .fillDate: return loc.s("fillin.inspector.date")
        case .fillPart: return loc.s("fillin.inspector.part")
        }
    }

    func accessibilityLabel(using loc: LocalizationManager = .shared) -> String {
        loc.s("fillin.tokenBar.itemLabel", fieldName, localizedTypeName(using: loc))
    }

    func accessibilityHint(using loc: LocalizationManager = .shared) -> String {
        loc.s("fillin.tokenBar.itemHint", fieldName, localizedTypeName(using: loc))
    }

    /// Regenerates standard `%fill...%` syntax via `FillInBuilder`.
    func buildMacro() throws -> String {
        switch self {
        case .fillText(let name, let defaultValue, let remember):
            return FillInBuilder.fillText(
                name: name,
                defaultValue: defaultValue,
                rememberLastValue: remember
            )
        case .fillArea(let name, let defaultValue, let remember):
            return FillInBuilder.fillArea(
                name: name,
                defaultValue: defaultValue,
                rememberLastValue: remember
            )
        case .fillPopup(let name, let options, let defaultValue, let remember):
            return FillInBuilder.fillPopup(
                name: name,
                options: options,
                defaultValue: defaultValue,
                rememberLastValue: remember
            )
        case .fillDate(let name, let format, let defaultValue, let remember):
            return FillInBuilder.fillDate(
                name: name,
                format: format,
                defaultValue: defaultValue,
                rememberLastValue: remember
            )
        case .fillPart(let name, let defaultOn, let content, let remember):
            return try FillInBuilder.fillPart(
                name: name,
                includeByDefault: defaultOn,
                content: content,
                rememberLastValue: remember
            )
        }
    }
}

/// Custom `NSTextAttachment` carrying a fill-in macro token and its exact serialized form.
final class FillInTokenAttachment: NSTextAttachment {
    let token: FillInTokenKind
    let rawMacro: String

    init(token: FillInTokenKind, rawMacro: String) {
        self.token = token
        self.rawMacro = rawMacro
        super.init(data: nil, ofType: nil)
        self.attachmentCell = FillInPillAttachmentCell(token: token)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// Renders a compact Crimson Glass tinted pill showing the fill-in type icon and field name,
/// scaled dynamically with `ThemeEngine` and adaptive to Light Mode and Increase Contrast.
final class FillInPillAttachmentCell: NSTextAttachmentCell {
    private let token: FillInTokenKind

    private var snapshot: ThemeSnapshot { ThemeEngine.currentSnapshot }
    private var pillFont: NSFont { snapshot.font(for: .caption, weight: .semibold) }
    private var horizontalPadding: CGFloat { snapshot.scaled(7) }
    private var iconSize: CGFloat { snapshot.scaled(11) }
    private var iconGap: CGFloat { snapshot.scaled(4) }
    private var pillHeight: CGFloat {
        let lineHeight = ceil(pillFont.ascender - pillFont.descender)
        return max(snapshot.scaled(20), lineHeight + snapshot.scaled(6))
    }

    init(token: FillInTokenKind) {
        self.token = token
        super.init(textCell: token.displayLabel)
    }

    @available(*, unavailable)
    required init(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func accessibilityRole() -> NSAccessibility.Role? {
        .button
    }

    override func accessibilityLabel() -> String? {
        token.accessibilityLabel()
    }

    override func accessibilityHelp() -> String? {
        token.accessibilityHint()
    }

    override func cellSize() -> NSSize {
        let current = snapshot
        let label = token.displayLabel as NSString
        let textWidth = ceil(label.size(withAttributes: [.font: pillFont]).width)
        let totalWidth = horizontalPadding + iconSize + iconGap + textWidth + horizontalPadding
        return NSSize(width: max(totalWidth, current.scaled(44)), height: pillHeight)
    }

    override func cellBaselineOffset() -> NSPoint {
        NSPoint(x: 0, y: -round(pillHeight * 0.225))
    }

    override func draw(withFrame cellFrame: NSRect, in controlView: NSView?) {
        let current = snapshot
        let highContrast = current.increaseContrast
        let insetRect = cellFrame.insetBy(dx: 1, dy: 1)
        let radius = current.scaled(5)
        let path = NSBezierPath(roundedRect: insetRect, xRadius: radius, yRadius: radius)

        DevTypeTheme.accent.withAlphaComponent(highContrast ? 0.22 : 0.16).setFill()
        path.fill()

        DevTypeTheme.accent.withAlphaComponent(highContrast ? 0.72 : 0.45).setStroke()
        path.lineWidth = current.borderWidth
        path.stroke()

        var textX = insetRect.minX + horizontalPadding
        let symbolSize = iconSize
        if let symbol = DevTypeTheme.tintedSymbol(
            token.symbolName,
            size: symbolSize,
            weight: .medium,
            color: DevTypeTheme.accentBright
        ) {
            let iconY = insetRect.midY - symbolSize / 2
            let iconRect = NSRect(x: textX, y: iconY, width: symbolSize, height: symbolSize)
            symbol.draw(in: iconRect)
            textX += symbolSize + iconGap
        }

        let label = token.displayLabel as NSString
        let attrs: [NSAttributedString.Key: Any] = [
            .font: pillFont,
            .foregroundColor: DevTypeTheme.textPrimary
        ]
        let textSize = label.size(withAttributes: attrs)
        let textY = insetRect.midY - textSize.height / 2
        let textRect = NSRect(
            x: textX,
            y: textY,
            width: max(0, insetRect.maxX - horizontalPadding - textX),
            height: textSize.height
        )
        label.draw(in: textRect, withAttributes: attrs)
    }
}

/// Lossless codec between raw `%fill...%` snippet text and attributed strings with pill attachments.
enum FillInTokenCodec {
    struct TokenMatch: Equatable {
        let token: FillInTokenKind
        let rawMacro: String
        let utf16Range: NSRange
    }

    private static let fillPrefixes = ["%filltext:", "%fillarea:", "%fillpopup:", "%filldate:", "%fillpart:"]

    /// Extracts every valid `%fill...%` macro in `rawText` with its UTF-16 range,
    /// using the same lossless scanner as `attributedString(from:baseAttributes:)`.
    static func extractTokens(from rawText: String) -> [TokenMatch] {
        guard rawText.contains("%fill") else { return [] }

        var matches: [TokenMatch] = []
        var index = rawText.startIndex
        while index < rawText.endIndex {
            guard rawText[index] == "%" else {
                index = rawText.index(after: index)
                continue
            }

            let rest = rawText[index...]
            if let matched = scanFillInSpan(in: rest) {
                let endIndex = rawText.index(index, offsetBy: matched.consumed)
                let utf16Range = NSRange(index..<endIndex, in: rawText)
                matches.append(
                    TokenMatch(
                        token: matched.token,
                        rawMacro: matched.rawMacro,
                        utf16Range: utf16Range
                    )
                )
                index = endIndex
                continue
            }

            index = rawText.index(after: index)
        }
        return matches
    }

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
            case .fillText(let name, let def, let remember):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillText(name: name, defaultValue: def, rememberLastValue: remember),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillArea(let name, let def, let remember):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillArea(name: name, defaultValue: def, rememberLastValue: remember),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillPopup(let name, let options, let def, let remember):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillPopup(name: name, options: options, defaultValue: def, rememberLastValue: remember),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillDate(let name, let format, let def, let remember):
                let consumed = rest.distance(from: rest.startIndex, to: headerEnd)
                return MatchedSpan(
                    token: .fillDate(name: name, format: format, defaultValue: def, rememberLastValue: remember),
                    rawMacro: headerSlice,
                    consumed: consumed
                )
            case .fillPartStart(let name, let defaultOn, let remember):
                // Match balanced %fillpart:...% ... %fillpartend% without corrupting nested sections.
                guard let endRange = rest[headerEnd...].range(of: "%fillpartend%") else { return nil }
                let innerContent = String(rest[headerEnd..<endRange.lowerBound])
                guard FillInBuilder.contentIsRepresentable(innerContent) else { return nil }
                let rawMacro = String(rest[rest.startIndex..<endRange.upperBound])
                let consumed = rest.distance(from: rest.startIndex, to: endRange.upperBound)
                return MatchedSpan(
                    token: .fillPart(
                        name: name,
                        defaultOn: defaultOn,
                        content: innerContent,
                        rememberLastValue: remember
                    ),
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
    private var isThemeRegistered = false

    var defaultTypingAttributes: [NSAttributedString.Key: Any] {
        [
            .font: DevTypeTheme.mono(.callout),
            .foregroundColor: DevTypeTheme.textPrimary
        ]
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        registerForThemeUpdatesIfNeeded()
    }

    private func registerForThemeUpdatesIfNeeded() {
        guard !isThemeRegistered else { return }
        isThemeRegistered = true
        ThemeEngine.shared.register(self, applyImmediately: false)
    }

    func applyTheme(_ snapshot: ThemeSnapshot) {
        let resolvedFont = snapshot.font(for: .callout, weight: .regular, family: .monospaced)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: resolvedFont,
            .foregroundColor: DevTypeTheme.textPrimary
        ]
        let activeUndoManager = undoManager
        activeUndoManager?.disableUndoRegistration()
        defer { activeUndoManager?.enableUndoRegistration() }

        typingAttributes = attributes
        if let storage = textStorage, storage.length > 0 {
            let fullRange = NSRange(location: 0, length: storage.length)
            storage.beginEditing()
            storage.addAttributes(attributes, range: fullRange)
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
        registerForThemeUpdatesIfNeeded()
        let attributed = FillInTokenCodec.attributedString(from: text, baseAttributes: defaultTypingAttributes)
        textStorage?.setAttributedString(attributed)
        typingAttributes = defaultTypingAttributes
    }

    func insertSerializedText(_ text: String, replacementRange: NSRange) {
        let attributed = FillInTokenCodec.attributedString(from: text, baseAttributes: defaultTypingAttributes)
        let targetRange = replacementRange.location == NSNotFound ? selectedRange() : replacementRange
        guard shouldChangeText(in: targetRange, replacementString: attributed.string) else { return }
        textStorage?.replaceCharacters(in: targetRange, with: attributed)
        typingAttributes = defaultTypingAttributes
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
        guard let pasted = PasteboardBroker.shared.readUserClipboardString() else { return }
        insertSerializedText(pasted, replacementRange: selectedRange())
    }

    override func mouseDown(with event: NSEvent) {
        if let hit = pillHit(atWindowPoint: event.locationInWindow) {
            onPillClicked?(hit.attachment, hit.characterIndex, hit.rect)
            return
        }
        super.mouseDown(with: event)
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
