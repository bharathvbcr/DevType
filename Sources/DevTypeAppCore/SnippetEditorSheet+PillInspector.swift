import AppKit
import ExpanderEngine

extension SnippetEditorController: NSPopoverDelegate {
    /// Presents `FillInPillInspectorController` in a transient popover anchored to `rect`
    /// inside `replacementView`, updating the underlying serialized macro range on Apply.
    func presentPillInspector(
        for token: FillInTokenKind,
        replacingRawRange rawRange: NSRange,
        anchoredAt rect: NSRect
    ) {
        if let existing = activePillPopover {
            existing.delegate = nil
            existing.close()
            activePillPopover = nil
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.delegate = self
        popover.animates = !DevTypeAccessibility.reduceMotion
        let inspector = FillInPillInspectorController(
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
                    self.closePillInspectorPopoverAndRestoreFocus(popover)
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
                self.closePillInspectorPopoverAndRestoreFocus(popover)
            },
            onCancel: { [weak self, weak popover] in
                self?.closePillInspectorPopoverAndRestoreFocus(popover)
            }
        )
        popover.contentViewController = inspector
        activePillPopover = popover
        if replacementView.window != nil {
            popover.show(relativeTo: rect, of: replacementView, preferredEdge: .maxY)
            inspector.focusInitialField()
        }
    }

    func popoverDidShow(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              popover === activePillPopover,
              let inspector = popover.contentViewController as? FillInPillInspectorController
        else {
            return
        }
        inspector.focusInitialField()
    }

    func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              popover === activePillPopover
        else {
            return
        }
        popover.delegate = nil
        activePillPopover = nil
        restoreFocusToReplacementViewAfterPillInspectorClose()
    }

    private func closePillInspectorPopoverAndRestoreFocus(_ popover: NSPopover?) {
        if let popover {
            if popover.isShown {
                popover.performClose(nil)
            }
            if activePillPopover === popover {
                popover.delegate = nil
                activePillPopover = nil
                restoreFocusToReplacementViewAfterPillInspectorClose()
            }
        } else {
            restoreFocusToReplacementViewAfterPillInspectorClose()
        }
    }

    func restoreFocusToReplacementViewAfterPillInspectorClose() {
        guard let window = viewIfLoaded?.window,
              window.attachedSheet == nil,
              replacementView.window === window,
              KeyViewLoopCoordinator.isEligible(replacementView)
        else {
            return
        }
        if window.firstResponder !== replacementView {
            window.makeFirstResponder(replacementView)
        }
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

    /// Returns `true` when the current caret in `replacementView` touches a `%fill...%` macro.
    var isCaretOnFillInMacro: Bool {
        let source = replacementView.string
        guard !source.isEmpty else { return false }
        let caret = replacementView.selectedRange().location
        return Self.fillInMacroRanges(in: source).contains { range in
            caret >= range.location && caret <= NSMaxRange(range)
        }
    }

    @objc func editFillInPillFromContextMenu(_ sender: Any?) {
        _ = presentFillInPillInspectorAtCaret()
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
