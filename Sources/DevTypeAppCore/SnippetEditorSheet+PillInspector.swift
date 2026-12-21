import AppKit
import ExpanderEngine

extension SnippetEditorController {
    var isPillInspectorOpen: Bool {
        pillInspectorPresenter.isOpen
    }

    func dismissPillInspector() {
        pillInspectorPresenter.dismiss()
    }

    // MARK: - Synchronized Fill-In Token Bar

    func makeFillInTokenBarContainer() -> NSView {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        container.isHidden = true
        container.setAccessibilityRole(.group)
        container.setAccessibilityLabel(loc.s("fillin.tokenBar.label"))
        return container
    }

    /// Rebuilds the `AdaptiveFlowRow` of `CapsuleButton` items beneath `replacementView`
    /// whenever the `%fill...%` macros parsed by `FillInTokenCodec` change, and collapses
    /// the bar to zero height when no fill-in macros are present.
    func syncFillInTokenBar() {
        guard let container = fillInTokenBarContainer else { return }
        let showEditor = !isBuiltInAITransform && !hasImage
        let matches = showEditor ? FillInTokenCodec.extractTokens(from: replacementView.string) : []

        let didRebuild = matches != fillInTokenMatches
        if didRebuild {
            fillInTokenMatches = matches
            rebuildFillInTokenBarRow(for: matches, in: container)
        }

        let shouldHide = matches.isEmpty
        let visibilityChanged = container.isHidden != shouldHide
            || fillInTokenBarCollapsedHeightConstraint?.isActive != shouldHide
        if visibilityChanged {
            container.isHidden = shouldHide
            fillInTokenBarTopConstraint?.constant = shouldHide ? 0 : 6
            fillInTokenBarCollapsedHeightConstraint?.isActive = shouldHide
        }

        if didRebuild || visibilityChanged {
            rebuildKeyViewLoop()
        }
    }

    private func rebuildFillInTokenBarRow(
        for matches: [FillInTokenCodec.TokenMatch],
        in container: NSView
    ) {
        fillInTokenBarRow?.removeFromSuperview()
        fillInTokenBarRow = nil
        fillInTokenButtons.removeAll()

        guard !matches.isEmpty else { return }

        var buttons: [CapsuleButton] = []
        buttons.reserveCapacity(matches.count)
        for (index, match) in matches.enumerated() {
            let button = CapsuleButton(
                title: match.token.displayLabel,
                symbol: match.token.symbolName,
                style: .secondary,
                target: self,
                action: #selector(fillInTokenButtonTapped(_:))
            )
            button.tag = index
            let axLabel = match.token.accessibilityLabel(using: loc)
            let axHint = match.token.accessibilityHint(using: loc)
            button.accessibilityLabelProvider = { _ in axLabel }
            button.setAccessibilityHelp(axHint)
            button.toolTip = axLabel
            buttons.append(button)
        }

        let row = AdaptiveFlowRow(views: buttons, horizontalSpacing: 6, rowSpacing: 6)
        container.addSubview(row)
        NSLayoutConstraint.activate([
            row.topAnchor.constraint(equalTo: container.topAnchor),
            row.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            row.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            row.bottomAnchor.constraint(equalTo: container.bottomAnchor)
        ])

        fillInTokenBarRow = row
        fillInTokenButtons = buttons
    }

    @objc func fillInTokenButtonTapped(_ sender: NSButton) {
        let index = sender.tag
        guard index >= 0, index < fillInTokenMatches.count else { return }
        let match = fillInTokenMatches[index]
        let rect = rectForCharacterRange(match.utf16Range)
        presentPillInspector(
            for: match.token,
            replacingRawRange: match.utf16Range,
            anchoredAt: rect,
            triggerTokenIndex: index
        )
    }

    // MARK: - Modal Inspector Sub-Sheet

    /// Presents `FillInPillInspectorController` as a modal sub-sheet via `ModalSheetPresenter`
    /// (`beginSheet` on the snippet editor window), updating the underlying serialized macro
    /// range on Apply and restoring focus cleanly to the triggering control on Apply or Cancel.
    func presentPillInspector(
        for token: FillInTokenKind,
        replacingRawRange rawRange: NSRange,
        anchoredAt rect: NSRect = .zero,
        triggerTokenIndex: Int? = nil
    ) {
        _ = rect
        pillInspectorPresenter.dismiss()

        let controller = FillInPillInspectorController(
            token: token,
            loc: loc,
            onApply: { [weak self] updated in
                guard let self else { return }
                self.pillInspectorPresenter.dismiss { [weak self] in
                    guard let self else { return }
                    let updatedMacro = (try? updated.token.buildMacro()) ?? updated.rawMacro
                    let text = self.replacementView.string as NSString
                    guard rawRange.location != NSNotFound,
                          NSMaxRange(rawRange) <= text.length else {
                        return
                    }
                    if self.replacementView.shouldChangeText(in: rawRange, replacementString: updatedMacro) {
                        self.replacementView.textStorage?.replaceCharacters(in: rawRange, with: updatedMacro)
                        self.replacementView.didChangeText()
                        self.replacementView.setSelectedRange(
                            NSRange(location: rawRange.location + (updatedMacro as NSString).length, length: 0)
                        )
                    }
                    self.syncFillInTokenBar()
                    self.refreshPreview()
                    if let triggerTokenIndex, !self.fillInTokenButtons.isEmpty {
                        let targetIndex = min(triggerTokenIndex, self.fillInTokenButtons.count - 1)
                        self.view.window?.makeFirstResponder(self.fillInTokenButtons[targetIndex])
                    }
                }
            },
            onCancel: { [weak self] in
                self?.pillInspectorPresenter.dismiss()
            }
        )

        let panel = FillInPillInspectorKeyablePanel(
            contentRect: NSRect(x: 0, y: 0, width: FillInPillInspectorController.baseWidth, height: 240),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        panel.keyboardPolicy = .form
        DevTypeTheme.styleFloatingPanel(panel)
        panel.animationBehavior = DevTypeAccessibility.reduceMotion ? .none : .default
        panel.configureTitle(controller.sheetTitle)
        if view.window != nil {
            panel.level = .normal
            panel.isMovableByWindowBackground = false
        }

        panel.contentViewController = controller
        controller.view.layoutSubtreeIfNeeded()
        let fitting = controller.view.fittingSize
        if fitting.width > 0, fitting.height > 0 {
            panel.setContentSize(fitting)
        }

        panel.submitHandler = { [weak controller] in
            controller?.applyTapped()
        }
        panel.cancelHandler = { [weak controller] in
            controller?.cancelTapped()
        }
        controller.rebuildKeyViewLoop(in: panel)

        pillInspectorPresenter.present(
            window: panel,
            controller: controller,
            from: view.window,
            initialFocus: {
                controller.focusNameField()
                DispatchQueue.main.async {
                    controller.focusNameField()
                }
            }
        )
    }

    /// Presents the modal pill inspector for the fill-in macro token under the caret (if any).
    /// Returns `true` when a fill-in macro was found and the inspector sheet opened.
    @discardableResult
    func presentFillInPillInspectorAtCaret() -> Bool {
        let source = replacementView.string
        guard !source.isEmpty else { return false }

        let caret = replacementView.selectedRange().location
        let matches = FillInTokenCodec.extractTokens(from: source)
        guard let match = matches.first(where: { item in
            caret >= item.utf16Range.location && caret <= NSMaxRange(item.utf16Range)
        }) else {
            return false
        }

        let rect = rectForCharacterRange(match.utf16Range)
        presentPillInspector(for: match.token, replacingRawRange: match.utf16Range, anchoredAt: rect)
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

    /// Finds raw ranges of `%fill...%` macro spans (including balanced `%fillpart:...%...%fillpartend%`)
    /// using `FillInTokenCodec`.
    static func fillInMacroRanges(in text: String) -> [NSRange] {
        FillInTokenCodec.extractTokens(from: text).map(\.utf16Range)
    }
}
