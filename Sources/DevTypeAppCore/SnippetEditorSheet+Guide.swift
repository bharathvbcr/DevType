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

    func syncEditorMetadata() {
        if isBuiltInAITransform || hasImage {
            charCountLabel.stringValue = ""
        } else {
            charCountLabel.stringValue = loc.s("editor.chars", replacementView.string.count)
        }
        updateListenButtonState()
    }

    func schedulePreviewRefresh() {
        previewRefreshWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.previewRefreshWorkItem = nil
            self.refreshPreview()
        }
        previewRefreshWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + Self.previewDebounceInterval,
            execute: workItem
        )
    }

    func cancelInFlightMarkdownPreview(resetCache: Bool = false) {
        markdownPreviewTask?.cancel()
        markdownPreviewTask = nil
        markdownPreviewRevision &+= 1
        if resetCache {
            let actor = markdownPreviewActor
            Task {
                await actor.reset()
            }
        }
    }

    func refreshPreview() {
        previewRefreshWorkItem?.cancel()
        previewRefreshWorkItem = nil

        if let aiKind = selectedAITransformKind {
            cancelInFlightMarkdownPreview()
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
            refreshScriptTrustState()
            return
        }

        if hasImage {
            cancelInFlightMarkdownPreview()
            charCountLabel.stringValue = ""
            let name = pickedImageURL?.lastPathComponent ?? attachedImagePath
            stage.updatePreview("🖼 \(name)", fillInsText: nil)
            updateListenButtonState()
            refreshScriptTrustState()
            return
        }
        let source = replacementView.string
        charCountLabel.stringValue = loc.s("editor.chars", source.count)
        updateListenButtonState()
        refreshScriptTrustState()

        let isMarkdownMode = !(plainChip?.isOn ?? true)
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            cancelInFlightMarkdownPreview(resetCache: true)
            stage.updatePreview("", fillInsText: nil)
            if isMarkdownMode, isMarkdownPreviewActive {
                markdownPreviewView.textStorage?.setAttributedString(NSAttributedString())
            }
            return
        }
        let lookup: (String) -> String? = { abbreviation in
            SnippetStore.shared.allSnippets.first(where: { $0.triggerKeyword == abbreviation })?.replacementText
        }
        let resolved = MacroParser.resolveNested(source, lookup: lookup)
        let fillCount = MacroParser.fillFields(in: MacroParser.parse(resolved)).count
        let fillInsText = fillCount > 0 ? loc.s("editor.fillins", fillCount) : nil
        let stageRendered = MacroPreview.render(resolved)

        if isMarkdownMode, isMarkdownPreviewActive {
            let previewInput = resolveMarkdownPreviewInput(
                for: source,
                preResolvedStage: stageRendered,
                lookup: lookup
            )
            let matchesStage = previewInput.literalRanges.isEmpty && previewInput.markdown == stageRendered
            let testOutput = lastTestRunOutput
            cancelInFlightMarkdownPreview()
            let revision = markdownPreviewRevision
            let actor = markdownPreviewActor

            markdownPreviewTask = Task { @MainActor [weak self] in
                let update = await actor.compileIncremental(
                    markdown: previewInput.markdown,
                    literalRanges: previewInput.literalRanges,
                    revision: revision
                )
                guard let self,
                      !Task.isCancelled,
                      self.markdownPreviewRevision == revision,
                      self.isMarkdownPreviewActive,
                      !(self.plainChip?.isOn ?? true),
                      let update else {
                    return
                }
                if let storage = self.markdownPreviewView.textStorage {
                    self.lastMarkdownPatchOutcome = MarkdownRichTextCompiler.applyPreviewPatch(
                        update,
                        to: storage,
                        baseFont: DevTypeTheme.font(.callout),
                        textColor: DevTypeTheme.textPrimary
                    )
                }
                self.lastMarkdownPreviewUpdate = update
                let stageText: String
                if matchesStage {
                    stageText = update.plainText
                } else {
                    stageText = MarkdownRichTextCompiler.compilePlainText(stageRendered)
                }
                self.stage.updatePreview(
                    self.lastTestRunOutput ?? testOutput ?? stageText,
                    fillInsText: fillInsText
                )
            }
            return
        }

        cancelInFlightMarkdownPreview()
        let stageText: String
        if isMarkdownMode {
            stageText = MarkdownRichTextCompiler.compilePlainText(stageRendered)
        } else {
            stageText = stageRendered
        }
        stage.updatePreview(
            lastTestRunOutput ?? stageText,
            fillInsText: fillInsText
        )
    }
}
