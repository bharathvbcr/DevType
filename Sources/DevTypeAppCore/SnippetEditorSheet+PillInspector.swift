import AppKit
import ExpanderEngine

extension SnippetEditorController {
    /// Presents `FillInPillInspectorController` in a transient popover anchored to `rect`
    /// inside `replacementView`, updating the underlying serialized macro range on Apply.
    func presentPillInspector(
        for token: FillInTokenKind,
        replacingRawRange rawRange: NSRange,
        anchoredAt rect: NSRect
    ) {
        activePillPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = !DevTypeAccessibility.reduceMotion
        popover.contentViewController = FillInPillInspectorController(
            token: token,
            loc: loc,
            onApply: { [weak self, weak popover] updated in
                guard let self else {
                    popover?.performClose(nil)
                    return
                }
                let updatedMacro = (try? updated.token.buildMacro()) ?? updated.rawMacro
                let text = self.replacementView.string as NSString
                guard rawRange.location != NSNotFound,
                      NSMaxRange(rawRange) <= text.length else {
                    popover?.performClose(nil)
                    return
                }
                if self.replacementView.shouldChangeText(in: rawRange, replacementString: updatedMacro) {
                    self.replacementView.textStorage?.replaceCharacters(in: rawRange, with: updatedMacro)
                    self.replacementView.didChangeText()
                    self.replacementView.setSelectedRange(
                        NSRange(location: rawRange.location + (updatedMacro as NSString).length, length: 0)
                    )
                }
                self.refreshPreview()
                popover?.performClose(nil)
            },
            onCancel: { [weak popover] in
                popover?.performClose(nil)
            }
        )
        popover.show(relativeTo: rect, of: replacementView, preferredEdge: .maxY)
        activePillPopover = popover
    }

    /// Presents the pill inspector for the fill-in macro token under the caret (if any).
    /// Returns `true` when a fill-in macro was found and the inspector popover opened.
    @discardableResult
    func presentFillInPillInspectorAtCaret() -> Bool {
        let source = replacementView.string
        let ns = source as NSString
        guard ns.length > 0 else { return false }

        let caret = replacementView.selectedRange().location
        let ranges = Self.fillInMacroRanges(in: source)
        guard let match = ranges.first(where: { range in
            caret >= range.location && caret <= NSMaxRange(range)
        }) else {
            return false
        }

        let macroText = ns.substring(with: match)
        let parsed = FillInTokenCodec.attributedString(from: macroText, baseAttributes: [:])
        var foundToken: FillInTokenKind?
        parsed.enumerateAttribute(.attachment, in: NSRange(location: 0, length: parsed.length)) { value, _, stop in
            if let attachment = value as? FillInTokenAttachment {
                foundToken = attachment.token
                stop.pointee = true
            }
        }
        guard let token = foundToken else { return false }

        let rect = rectForCharacterRange(match)
        presentPillInspector(for: token, replacingRawRange: match, anchoredAt: rect)
        return true
    }

    private func rectForCharacterRange(_ range: NSRange) -> NSRect {
        guard let layoutManager = replacementView.layoutManager,
              let textContainer = replacementView.textContainer else {
            return replacementView.bounds
        }
        let glyphRange = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        let origin = replacementView.textContainerOrigin
        rect.origin.x += origin.x
        rect.origin.y += origin.y
        return rect.isEmpty ? replacementView.bounds : rect
    }

    /// Finds raw ranges of `%fill...%` macro spans (including balanced `%fillpart:...%...%fillpartend%`).
    static func fillInMacroRanges(in text: String) -> [NSRange] {
        let pattern = #"%fillpart:[^%]+%[\s\S]*?%fillpartend%|%fill(?:text|area|popup):[^%]+%"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map(\.range)
    }
}
