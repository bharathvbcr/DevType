import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    // MARK: §1 — new-snippet guide

    func applyGuideVisibility() {
        // The composer is pinned top and bottom, so it absorbs the guide's
        // height automatically — there is no second constant to keep in step.
        guideCollapsedHeightConstraint?.isActive = !guideVisible
        if let guideView {
            setViewVisibility(guideView, isHidden: !guideVisible)
        }
        // The guide has its own Hide button. A header button still reading "Show tips" next to
        // visible tips was wrong, and a second Hide would be redundant.
        if let helpButton {
            helpButton.toolTip = loc.s("guide.show")
            setViewVisibility(helpButton, isHidden: guideVisible)
        }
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
        syncFillInTokenBar()
    }

    private struct MarkdownPreviewCompilationSnapshot: Sendable {
        let revision: UInt64
        let renderWebPreview: Bool
        let previewMarkdown: String
        let previewLiteralRanges: [NSRange]
        let stageRendered: String
        let isDarkMode: Bool
        let fontSize: CGFloat
        let lastTestRunOutput: String?
        let fillInsText: String?
    }

    private struct MarkdownPreviewCompilationResult: Sendable {
        let revision: UInt64
        let previewHTML: MarkdownRichTextCompiler.PreviewHTMLOutput?
        let stageText: String
        let isDarkMode: Bool
        let fontSize: CGFloat
        let lastTestRunOutput: String?
        let fillInsText: String?
    }

    func cancelPendingPreviewCompilation() {
        previewRefreshWorkItem?.cancel()
        previewRefreshWorkItem = nil
        previewCompilationWorkItem?.cancel()
        previewCompilationWorkItem = nil
        previewRevision &+= 1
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

    func refreshPreview() {
        cancelPendingPreviewCompilation()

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
            syncFillInTokenBar()
            refreshScriptTrustState()
            return
        }

        if hasImage {
            charCountLabel.stringValue = ""
            let name = pickedImageURL?.lastPathComponent ?? attachedImagePath
            stage.updatePreview("🖼 \(name)", fillInsText: nil)
            updateListenButtonState()
            syncFillInTokenBar()
            refreshScriptTrustState()
            return
        }
        let source = replacementView.string
        charCountLabel.stringValue = loc.s("editor.chars", source.count)
        updateListenButtonState()
        syncFillInTokenBar()
        refreshScriptTrustState()

        let isMarkdownMode = !(plainChip?.isOn ?? true) && !isRichTextMode
        let trimmed = source.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            stage.updatePreview("", fillInsText: nil)
            if isMarkdownMode, isMarkdownPreviewActive {
                markdownPreviewController.clear()
            }
            return
        }
        let lookup: (String) -> String? = { abbreviation in
            SnippetStore.shared.allSnippets.first(where: { $0.triggerKeyword == abbreviation })?.replacementText
        }
        let resolved = MacroParser.resolveNested(source, lookup: lookup)
        let fillCount = MacroParser.fillFields(in: MacroParser.parse(resolved)).count
        let stageRendered = MacroPreview.render(resolved)
        let fillInsText = fillCount > 0 ? loc.s("editor.fillins", fillCount) : nil
        guard isMarkdownMode else {
            stage.updatePreview(
                lastTestRunOutput ?? stageRendered,
                fillInsText: fillInsText
            )
            return
        }

        let renderWebPreview = isMarkdownPreviewActive
        let previewInput: (markdown: String, literalRanges: [NSRange])
        if renderWebPreview {
            previewInput = resolveMarkdownPreviewInput(
                for: source,
                preResolvedStage: stageRendered,
                lookup: lookup
            )
        } else {
            previewInput = (stageRendered, [])
        }

        let snapshot = MarkdownPreviewCompilationSnapshot(
            revision: previewRevision,
            renderWebPreview: renderWebPreview,
            previewMarkdown: previewInput.markdown,
            previewLiteralRanges: previewInput.literalRanges,
            stageRendered: stageRendered,
            isDarkMode: isDarkPreviewAppearance,
            fontSize: DevTypeTheme.font(.callout).pointSize,
            lastTestRunOutput: lastTestRunOutput,
            fillInsText: fillInsText
        )
        let htmlCompiler = compilePreviewHTML
        let plainTextCompiler = compilePreviewPlainText

        let workItem = DispatchWorkItem { [weak self] in
            let compiledHTML: MarkdownRichTextCompiler.PreviewHTMLOutput?
            let stageText: String
            if snapshot.renderWebPreview {
                let preview = htmlCompiler(snapshot.previewMarkdown, snapshot.previewLiteralRanges)
                compiledHTML = preview
                if snapshot.previewLiteralRanges.isEmpty, snapshot.previewMarkdown == snapshot.stageRendered {
                    stageText = preview.plainText
                } else {
                    stageText = plainTextCompiler(snapshot.stageRendered)
                }
            } else {
                compiledHTML = nil
                stageText = plainTextCompiler(snapshot.stageRendered)
            }

            let result = MarkdownPreviewCompilationResult(
                revision: snapshot.revision,
                previewHTML: compiledHTML,
                stageText: stageText,
                isDarkMode: snapshot.isDarkMode,
                fontSize: snapshot.fontSize,
                lastTestRunOutput: snapshot.lastTestRunOutput,
                fillInsText: snapshot.fillInsText
            )
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.applyCompiledMarkdownPreview(result)
                }
            }
        }
        previewCompilationWorkItem = workItem
        previewCompilationQueue.async(execute: workItem)
    }

    private func applyCompiledMarkdownPreview(_ result: MarkdownPreviewCompilationResult) {
        guard previewRevision == result.revision else { return }
        previewCompilationWorkItem = nil
        guard selectedAITransformKind == nil, !hasImage, !(plainChip?.isOn ?? true), !isRichTextMode else { return }

        if let previewHTML = result.previewHTML, isMarkdownPreviewActive {
            markdownPreviewController.update(
                html: previewHTML.html,
                plainText: previewHTML.plainText,
                isDarkMode: result.isDarkMode,
                fontSize: result.fontSize
            )
        }
        stage.updatePreview(
            result.lastTestRunOutput ?? result.stageText,
            fillInsText: result.fillInsText
        )
        onMarkdownPreviewApplied?(result.revision)
    }
}
