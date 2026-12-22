import AppKit
import ExpanderEngine
import UniformTypeIdentifiers

extension SnippetEditorController {
    @objc func saveTapped() {
        guard !isSaving else { return }
        // End field editing before reading token arrays so trailing text in either
        // `NSTokenField` finalizes on Save button click and ⌘Return alike.
        if let window = view.window,
           let editor = window.firstResponder as? NSTextView,
           editor.isFieldEditor {
            // Ending the edit commits trailing text as a token without the token delegate, so
            // a rejected pending tag is caught first and stays editable, with focus, for correction.
            if (editor.delegate as? NSTokenField) === tagTokenField,
               !validateUncommittedTags(in: editor.string) {
                return
            }
            guard window.makeFirstResponder(nil) else { return }
        }
        finalizeAliasTokensForSave()
        guard finalizeAndValidateTagsForSave() else { return }

        let replacement = replacementView.string
        let aiTransformKind = selectedAITransformKind
        let isBuiltInAI = aiTransformKind != nil && aiTransformKind != .custom
        let isCustomAI = aiTransformKind == .custom
        let isRTFD = isRichTextMode && !isBuiltInAI && !isCustomAI && !hasImage
        let triggerEvaluation = evaluateTriggerAuthoring()

        let needsRTFDConversionConfirmation = !didConfirmRTFDFormatConversion
            && existing?.isRTFDFormatted == true
            && !isRTFD
            && !isBuiltInAI
            && !isCustomAI
            && !hasImage
        if needsRTFDConversionConfirmation {
            var previewState = formState
            previewState.reduce(
                .submitAttempted(
                    triggerValidation: triggerEvaluation.validation,
                    hasImage: hasImage,
                    replacement: replacement,
                    aiTransformKind: aiTransformKind,
                    invocationMode: currentInvocationMode
                ),
                loc: loc
            )
            if previewState.isSaving {
                let targetFormatName = loc.s(plainChip.isOn ? "editor.plainText" : "editor.richtext.format.markdown")
                DevTypeAlert.present(
                    title: loc.s("editor.richtext.confirmConvert.title"),
                    message: loc.s("editor.richtext.confirmConvert.message", targetFormatName),
                    style: .warning,
                    buttons: [
                        loc.s("editor.richtext.confirmConvert.confirm"),
                        loc.s("common.cancel")
                    ],
                    destructiveFirstButton: true,
                    window: view.window
                ) { [weak self] index in
                    guard let self, index == 0 else { return }
                    self.didConfirmRTFDFormatConversion = true
                    self.commitSave()
                }
                return
            }
        }

        commitSave()
    }

    private func commitSave() {
        guard !isSaving else { return }
        let trigger = triggerField.stringValue.trimmingCharacters(in: .whitespaces)
        let replacement = replacementView.string
        let aiTransformKind = selectedAITransformKind
        let isBuiltInAI = aiTransformKind != nil && aiTransformKind != .custom
        let isCustomAI = aiTransformKind == .custom
        let isRTFD = isRichTextMode && !isBuiltInAI && !isCustomAI && !hasImage
        let plainReplacement = isRTFD
            ? RTFDRichTextCompiler.plainTextFallback(from: replacementView.attributedString())
            : replacement
        let rtfdPlan: RTFDSavePlan = isRTFD
            ? Self.rtfdSavePlan(
                existingRTFDPath: existing?.isRTFDFormatted == true ? (existing?.rtfdPath ?? "") : "",
                loadFailed: rtfdLoadFailed,
                loadedData: loadedRTFDData,
                currentData: currentRTFDDataForDirtyCheck()
            )
            : .stageNew
        let invocationMode = currentInvocationMode
        let triggerEvaluation = evaluateTriggerAuthoring()
        dispatch(
            .submitAttempted(
                triggerValidation: triggerEvaluation.validation,
                hasImage: hasImage || (isRTFD && rtfdLoadFailed),
                replacement: replacement,
                aiTransformKind: aiTransformKind,
                invocationMode: invocationMode
            )
        )
        guard formState.isSaving else { return }

        let effectiveCaseMode = effectiveCaseModeForDraft()
        let effectiveMode = effectiveDelimiterModeForDraft()
        let title = titleField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)

        var snippet = existing ?? SnippetModel(
            title: "",
            triggerKeyword: trigger,
            replacementText: plainReplacement
        )
        snippet.title = title.isEmpty
            ? Self.derivedTitle(
                from: plainReplacement,
                aiTransformKind: aiTransformKind,
                localization: loc
            )
            : title
        snippet.triggerKeyword = trigger
        snippet.invocationMode = invocationMode
        if trigger.isEmpty {
            snippet.isRegexTrigger = false
            snippet.isParameterizedTrigger = false
            snippet.triggerAliases = []
        } else {
            // Literal, parameterized and regex are exclusive: with the Regex chip on, braces are
            // regex quantifiers, so brace syntax never makes a regex trigger parameterized.
            snippet.isRegexTrigger = regexChip.isOn
            snippet.isParameterizedTrigger = triggerEvaluation.isParameterizedTrigger
            snippet.triggerAliases = Self.allowsTriggerAliases(
                isRegexTrigger: snippet.isRegexTrigger,
                isParameterizedTrigger: snippet.isParameterizedTrigger,
                hasTrigger: true
            ) ? currentTriggerAliases : []
        }

        // Tags are rebuilt from the chips rather than appended to, so switching one off
        // actually removes it. Suggestions are then normalized against what survived, so an
        // accepted suggestion cannot duplicate a tag the snippet already had.
        snippet.tags = SnippetTagAssembly.finalTags(
            kept: keptExistingTags,
            accepted: acceptance?.tagsToApply ?? []
        )

        // §4.4: the matcher has honoured these on every keystroke since they were added, and
        // both importers round-trip them — this is the first path that can *write* one.
        snippet.includeApps = appScope.includeApps
        snippet.excludeApps = appScope.excludeApps
        snippet.includeWindowTitles = appScope.includeWindowTitles
        snippet.excludeWindowTitles = appScope.excludeWindowTitles
        snippet.includeURLs = appScope.includeURLs
        snippet.excludeURLs = appScope.excludeURLs

        if isBuiltInAI {
            snippet.imagePath = ""
            snippet.rtfdPath = ""
            snippet.replacementText = ""
        } else if isCustomAI {
            snippet.imagePath = ""
            snippet.rtfdPath = ""
            snippet.replacementText = replacement
        } else if hasImage {
            // A picked file is copied by `SnippetEditTransaction`; until the host library save
            // lands, the old stored attachment remains intact and this model carries no path.
            snippet.imagePath = pickedImageURL == nil ? attachedImagePath : ""
            snippet.rtfdPath = ""
            snippet.replacementText = ""
        } else if isRTFD {
            // The `.rtfd` package is staged transactionally by `SnippetEditTransaction`, unless
            // the body is unchanged or the existing package never loaded (see `rtfdSavePlan`).
            snippet.imagePath = ""
            if case .reuseExisting(let path) = rtfdPlan {
                snippet.rtfdPath = path
                if rtfdLoadFailed, let existing { snippet.replacementText = existing.replacementText }
                else { snippet.replacementText = plainReplacement }
            } else {
                snippet.replacementText = plainReplacement
            }
        } else {
            snippet.imagePath = ""
            snippet.rtfdPath = ""
            snippet.replacementText = replacement
        }

        snippet.caseModeOverride = selectedCaseModeOverride
        snippet.isCaseSensitive = effectiveCaseMode.isCaseSensitive
        snippet.propagateCase = effectiveCaseMode.propagateCase
        snippet.ignoreGroupAffixes = ignoreGroupAffixesChip.isOn
        snippet.delimiterModeOverride = selectedDelimiterModeOverride
        snippet.requireWordBoundary = effectiveMode.requiresDelimiter
        snippet.isPlainText = plainChip.isOn && !isRTFD
        snippet.contentFormat = isRTFD ? .rtfd : (plainChip.isOn ? nil : .markdown)
        snippet.enabled = enabledChip.isOn
        snippet.aiTransform = selectedAITransform

        snippet.updatedAt = Date()
        resourceTransaction.saveAsync(
            snippet: snippet,
            existing: existing,
            pickedImageURL: (isBuiltInAI || isCustomAI || isRTFD) ? nil : pickedImageURL,
            pendingRTFDDocument: (isRTFD && rtfdPlan == .stageNew) ? currentRTFDDocumentSnapshot() : nil,
            secretIntent: .remove,
            groupID: selectedGroupID,
            persist: persist
        ) { [weak self] outcome in
            guard let self else { return }
            switch outcome {
            case .committed:
                self.commitPendingScriptApprovalIfNeeded(for: snippet)
                self.clearRichTextSessionSnapshot()
                self.dispatch(.saveCompleted)
                self.onDismiss()
            case .committedWithWarning:
                self.commitPendingScriptApprovalIfNeeded(for: snippet)
                self.clearRichTextSessionSnapshot()
                self.dispatch(.saveCompleted)
                DevTypeAlert.present(
                    title: self.loc.s("editor.transaction.commitWarning.title"),
                    message: self.loc.s("editor.transaction.commitWarning.message"),
                    style: .warning,
                    buttons: [self.loc.s("common.ok")],
                    handler: nil
                )
                self.onDismiss()
            case .failed(let failure):
                self.dispatch(.saveFailed(self.transactionMessage(for: failure)))
            }
        }
    }

    private func transactionMessage(for failure: SnippetEditTransactionFailure) -> String {
        switch failure {
        case .imageStaging:
            return loc.s("editor.transaction.imageStageFailed")
        case .rtfdStaging:
            return loc.s("editor.transaction.rtfdStageFailed")
        case .secretRead:
            return loc.s("editor.transaction.secretReadFailed")
        case .secretWrite:
            return loc.s("editor.transaction.secretWriteFailed")
        case .persistence(let outcome):
            switch outcome {
            case .saved, .savedWithoutBackup:
                return loc.s("editor.transaction.saveFailed")
            case .blockedByNewerSchema:
                return loc.s("editor.transaction.newerSchema")
            case .blockedByRemoteChange:
                return loc.s("editor.transaction.remoteChange")
            case .failed:
                return loc.s("editor.transaction.saveFailed")
            case .libraryTooLarge(let byteCount, let limit):
                return SnippetStore.SaveOutcome.libraryTooLargeMessage(byteCount: byteCount, limit: limit, loc: loc)
            }
        case .commitCleanup:
            return loc.s("editor.transaction.cleanupFailed")
        case .rollback:
            return loc.s("editor.transaction.rollbackFailed")
        }
    }
}
