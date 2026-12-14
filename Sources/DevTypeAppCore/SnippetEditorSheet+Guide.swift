import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    // MARK: §1 — new-snippet guide

    func applyGuideVisibility() {
        // The composer is pinned top and bottom, so it absorbs the guide's
        // height automatically — there is no second constant to keep in step.
        guideHeightConstraint?.constant = guideVisible ? SnippetEditorGuideView.preferredHeight : 0
        guideView?.isHidden = !guideVisible
        let key = guideVisible ? "guide.hide" : "guide.show"
        helpButton?.toolTip = loc.s(key)
        helpButton?.setAccessibilityLabel(loc.s(key))
        // Guarded: this runs once from inside `loadView`, where touching `view`
        // before it is assigned would re-enter `loadView` forever.
        if isViewLoaded { view.layoutSubtreeIfNeeded() }
        rebuildKeyViewLoop()
    }

    @objc func toggleGuide() {
        guard guideView != nil else { return }
        guideVisible.toggle()
        SnippetEditorGuideView.isDismissed = !guideVisible
        applyGuideVisibility()
        if guideVisible { triggerDidChange() }
    }

    func dismissGuide() {
        guideVisible = false
        SnippetEditorGuideView.isDismissed = true
        applyGuideVisibility()
    }

    /// §1: one click fills trigger *and* body, so the first thing a new user sees
    /// is a snippet that actually works.
    func applyStarter(_ starter: SnippetStarterTemplate) {
        guard !hasImage else {
            confirmImageRemoval(
                titleKey: "editor.image.removeConfirm.title",
                messageKey: "editor.image.removeConfirm.message",
                confirmKey: "editor.image.removeConfirm.confirm"
            ) { [weak self] in
                guard let self else { return }
                self.clearImageDraft()
                self.applyStarter(starter)
            }
            return
        }
        if isBuiltInAITransform {
            aiTransformPopup.selectItem(at: 0)
            updateAITransformUI()
        }
        triggerField.stringValue = starter.trigger
        if titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            titleField.stringValue = loc.s(starter.titleKey)
        }
        replacementView.string = starter.replacement
        lastTextLength = (replacementView.string as NSString).length
        placeholderRanges = []
        placeholderCursor = 0
        updateImageUI()
        triggerDidChange()
        view.window?.makeFirstResponder(replacementView)
        replacementView.setSelectedRange(NSRange(location: lastTextLength, length: 0))
    }

    func refreshPreview() {
        if let aiKind = selectedAITransformKind {
            let kindName = loc.s(aiKind.localizationKey)
            if aiKind == .custom {
                let source = replacementView.string
                charCountLabel.stringValue = loc.s("editor.chars", source.count)
                if let instructions = AIActionSelection.normalized(source) {
                    stage.updatePreview("✦ \(kindName): \(instructions)", fillInsText: nil)
                } else {
                    stage.updatePreview("✦ \(kindName)", fillInsText: nil)
                }
            } else {
                charCountLabel.stringValue = ""
                stage.updatePreview("✦ \(kindName)", fillInsText: nil)
            }
            updateListenButtonState()
            return
        }
        if hasImage {
            charCountLabel.stringValue = ""
            let name = pickedImageURL?.lastPathComponent ?? attachedImagePath
            stage.updatePreview("🖼 \(name)", fillInsText: nil)
            updateListenButtonState()
            return
        }
        let source = replacementView.string
        charCountLabel.stringValue = loc.s("editor.chars", source.count)
        updateListenButtonState()

        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stage.updatePreview("", fillInsText: nil)
            if !(plainChip?.isOn ?? true) {
                refreshMarkdownPreviewContent()
            }
            return
        }
        let resolved = MacroParser.resolveNested(source) { abbreviation in
            SnippetStore.shared.allSnippets.first(where: { $0.triggerKeyword == abbreviation })?.replacementText
        }
        let fillCount = MacroParser.fillFields(in: MacroParser.parse(resolved)).count
        let stageRendered = MacroPreview.render(resolved)
        let stageText: String
        if !(plainChip?.isOn ?? true) {
            stageText = MarkdownRichTextCompiler.compile(stageRendered).plainText
            refreshMarkdownPreviewContent()
        } else {
            stageText = stageRendered
        }
        stage.updatePreview(
            stageText,
            fillInsText: fillCount > 0 ? loc.s("editor.fillins", fillCount) : nil
        )
    }
}
