import XCTest
import ExpanderEngine
@testable import DevTypeAppCore

/// Every localization key the UI layer *names* must exist in every shipped string table.
///
/// `LocalizationManager.lookup` ends in `?? key`: a key that is not in the table is not an
/// error, it is a label that reads `"macro.category.date"` to the user. `LocalizationParityTests`
/// (in `ExpanderEngineTests`) proves the three tables agree with *each other* — it cannot see a
/// key that all three are missing because the only mention of it lives in `DevTypeAppCore`.
///
/// This is the half of the check that needed the UI to be importable, which is why
/// `DevTypeAppCore` was split out of the `DevTypeApp` executable target.
final class AppStringKeyCoverageTests: XCTestCase {

    private lazy var tables: [(AppLanguage, [String: String])] =
        AppLanguage.concreteCases.map { ($0, LocalizationManager.stringTable(for: $0)) }

    /// Fails once per (key, language) so a missing translation names itself.
    private func assertResolves(
        _ key: String,
        origin: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        for (language, table) in tables {
            XCTAssertNotNil(
                table[key],
                "\(origin) names \"\(key)\", missing from the \(language.rawValue) table — "
                    + "the UI would render the raw key",
                file: file,
                line: line
            )
        }
    }

    func testTablesAreLoaded() {
        XCTAssertEqual(tables.count, 3)
        for (language, table) in tables {
            XCTAssertFalse(table.isEmpty, "\(language.rawValue) table is empty")
        }
    }

    func testMacroCategoryTitleKeysResolve() {
        for category in MacroCategory.allCases {
            assertResolves(category.titleKey, origin: "MacroCategory.\(category.rawValue)")
        }
    }

    /// `nameKey` is empty when `literalName` supplies the row's title instead (e.g. `%|%`),
    /// so only non-empty keys are required to resolve — but a descriptor must have one or
    /// the other, or the palette row has no title at all.
    func testMacroDescriptorKeysResolve() {
        for descriptor in CommandPaletteCatalog.macros {
            XCTAssertTrue(
                !descriptor.nameKey.isEmpty || descriptor.literalName != nil,
                "macro \"\(descriptor.id)\" has neither a nameKey nor a literalName"
            )
            if !descriptor.nameKey.isEmpty {
                assertResolves(descriptor.nameKey, origin: "macro \"\(descriptor.id)\".nameKey")
            }
            XCTAssertFalse(
                descriptor.detailKey.isEmpty,
                "macro \"\(descriptor.id)\" has no detailKey"
            )
            assertResolves(descriptor.detailKey, origin: "macro \"\(descriptor.id)\".detailKey")
        }
    }

    func testSnippetTemplateTitleKeysResolve() {
        XCTAssertFalse(SnippetTemplateCatalog.all.isEmpty)
        for template in SnippetTemplateCatalog.all {
            assertResolves(template.titleKey, origin: "template \"\(template.id)\"")
        }
    }

    /// A `%@`-bearing format reached with no argument renders the literal `%@`. Every descriptor
    /// that passes a `detailArgument` must therefore have a placeholder in all three languages,
    /// and every one that passes none must have a placeholder in none of them.
    func testMacroDetailFormatsMatchTheirArgumentArity() {
        for descriptor in CommandPaletteCatalog.macros {
            let expectsArgument = descriptor.detailArgument != nil
            for (language, table) in tables {
                guard let format = table[descriptor.detailKey] else { continue }
                XCTAssertEqual(
                    format.contains("%@"),
                    expectsArgument,
                    "macro \"\(descriptor.id)\" \(expectsArgument ? "passes" : "passes no")"
                        + " detailArgument, but the \(language.rawValue) format"
                        + " \(format.contains("%@") ? "has" : "has no") %@"
                )
            }
        }
    }

    func testAIModelAvailabilityReasonKeysResolveAndAreDistinct() {
        let allReasons = AIModelAvailability.Reason.allCases
        XCTAssertTrue(
            allReasons.contains(.buildLacksFoundationModels),
            "The build-vs-OS split is the point of this test; it cannot be dropped silently."
        )
        var seenKeys = Set<String>()
        for reason in allReasons {
            let key = reason.localizationKey
            XCTAssertFalse(key.isEmpty)
            XCTAssertFalse(seenKeys.contains(key), "Duplicate localization key \(key) for \(reason)")
            seenKeys.insert(key)
            assertResolves(key, origin: "AIModelAvailability.Reason.\(reason)")
        }
        XCTAssertEqual(seenKeys.count, allReasons.count)
    }

    /// `AITransformError.localizationKey` is the single owner of each case's string; every key
    /// it names must exist in every table. The switch there is exhaustive, so a new case
    /// cannot ship without a key — this list is what checks the key has text behind it.
    func testAITransformErrorKeysResolve() {
        var errors: [AITransformError] = [
            .unavailable(.unsupportedOS), .busy, .emptyInput, .missingInstructions,
            .inputTooLarge(estimatedTokens: 1, contextSize: 1), .guardrailViolation,
            .exceededContextWindowSize, .rateLimited, .unsupportedLanguageOrLocale,
            .assetsUnavailable, .decodingFailure, .responseTruncated, .refusal, .concurrentRequests,
            .unsupportedGuide, .languageDrift, .unexpectedRewrite, .promptEcho, .discarded,
            .deferredBySystem, .localServerUnreachable, .localEndpointInvalid,
            .localResponseTooLarge, .cloudConsentRequired, .cloudAPIKeyMissing,
            .cloudKeychainUnavailable, .cloudAuthenticationFailed, .cloudQuotaExhausted,
            .cloudRequestTimedOut, .cloudProviderUnreachable, .cloudResponseTooLarge,
            .unknown("x")
        ]
        errors.append(contentsOf: AIEgressBlockReason.allCases.map(AITransformError.egressBlocked))
        for error in errors {
            assertResolves(error.localizationKey, origin: "AITransformError.\(error)")
        }
        for mode in AIProviderMode.allCases {
            assertResolves(mode.localizationKey, origin: "AIProviderMode.\(mode)")
        }
        for provider in CloudAIProvider.allCases {
            assertResolves(provider.localizationKey, origin: "CloudAIProvider.\(provider)")
        }
        for key in [
            "prefs.ai.pill.cloudProvider",
            "prefs.ai.cloud.provider",
            "prefs.ai.cloud.model",
            "prefs.ai.cloud.apiKey",
            "prefs.ai.cloud.hint",
            "prefs.ai.cloud.disclosure",
            "prefs.ai.cloud.consent"
        ] {
            assertResolves(key, origin: "AIPreferencesViewController.cloud")
        }
    }

    func testPreEgressPrivacyAndRouteKeysResolve() {
        for key in [
            "ai.route.local",
            "ai.route.cloud",
            "ai.preview.redactedCount",
            "ai.preview.placeholderWarning",
            "prefs.ai.pill.cloud",
            "prefs.ai.privacy.cloud",
            "prefs.general.appRules.aiEgress",
            "prefs.general.appRules.aiEgress.help",
            "prefs.general.appRules.aiEgress.inherit",
            "prefs.general.appRules.aiEgress.allowCloud",
            "prefs.general.appRules.aiEgress.localOnly",
            "prefs.general.appRules.aiEgress.blockAI"
        ] {
            assertResolves(key, origin: "PreEgressPrivacyUI")
        }
    }

    /// The menu-bar tooltip shown when secure clipboard paste leaves the payload for a manual ⌘V.
    func testSecureClipboardManualPasteHintKeyResolves() {
        assertResolves(
            TextInjectionPipeline.secureClipboardManualPasteHintKey,
            origin: "TextInjectionPipeline.secureClipboardManualPasteHintKey"
        )
    }

    /// Capture failures that used to collapse into "No speech detected" each name their own fault.
    func testVoiceCaptureFailureKeysResolve() {
        for key in [
            "voice.error.microphoneStalled",
            "voice.error.noAudioCaptured",
            "voice.error.sessionInternal",
        ] {
            assertResolves(key, origin: "VoiceDictationController.baseMessage")
        }
    }

    func testVoiceBuildLacksSpeechKeyResolves() {
        assertResolves(
            "prefs.voice.speechModels.status.buildLacksSpeech",
            origin: "AppleSpeechReadinessDisplayState.buildLacksSpeechAnalyzer"
        )
    }

    func testFillInDraftAndPinKeysResolve() {
        for key in [
            "fillin.pin",
            "fillin.unpin",
            "fillin.draft.restored",
            "fillin.hint.newline",
        ] {
            assertResolves(key, origin: "FillInPanel")
        }
    }

    func testPaletteActionAndClipboardCommandKeysResolve() {
        for key in [
            "search.hint.actions",
            "palette.command.createSnippetFromClipboard",
            "palette.command.createSnippetFromClipboard.detail",
            "palette.command.editLastExpandedSnippet",
            "palette.command.editLastExpandedSnippet.detail",
            "prefs.hotkeys.newSnippetFromSelection",
            "prefs.hotkeys.newSnippetFromSelection.hint",
            "prefs.hotkeys.newSnippetFromClipboard",
            "prefs.hotkeys.newSnippetFromClipboard.hint",
            "prefs.hotkeys.editLastExpandedSnippet",
            "prefs.hotkeys.editLastExpandedSnippet.hint",
            "home.hotkeys.newSnippetFromSelection",
            "home.hotkeys.newSnippetFromClipboard",
            "home.hotkeys.editLastExpandedSnippet",
            "toast.recentSnippet.none",
            "toast.clipboard.private",
            "palette.action.run",
            "palette.action.copy",
            "palette.action.edit",
            "palette.action.duplicate",
            "palette.action.delete",
        ] {
            assertResolves(key, origin: "InlineSearchPanel / CommandPaletteCatalog")
        }

        for toastKey in [
            "palette.snippet.duplicated.toast",
            "palette.snippet.deleted.toast",
        ] {
            assertResolves(toastKey, origin: "AppDelegate+Hotkeys")
            for (language, table) in tables {
                guard let format = table[toastKey] else { continue }
                XCTAssertTrue(
                    format.contains("%@"),
                    "\(toastKey) in \(language.rawValue) must include a %@ placeholder for the snippet title"
                )
            }
        }
    }

    func testKeyboardAndVoiceOverAnnouncementKeysResolve() {
        // `ax.announce.resultsCount` is plural (`loc.p`): every table carries `.other`;
        // en also carries `.one` so a single hit reads "1 result", not "1 results".
        let countKeys = [
            "ax.announce.resultsCount.other",
            "ax.announce.bulkModeEntered"
        ]
        for key in countKeys {
            assertResolves(key, origin: "VoiceOverAnnouncementCoordinator")
            for (language, table) in tables {
                guard let format = table[key] else { continue }
                XCTAssertTrue(
                    format.contains("%d"),
                    "\(key) in \(language.rawValue) must include a %d placeholder"
                )
            }
        }

        let english = LocalizationManager.stringTable(for: .en)
        XCTAssertEqual(english["ax.announce.resultsCount.one"], "%d result")
        for (language, table) in tables {
            XCTAssertNil(
                table["ax.announce.resultsCount"],
                "ax.announce.resultsCount in \(language.rawValue) must be split into plural variants"
            )
        }

        assertResolves("ax.announce.actionsOpened", origin: "InlineSearchPanel")
        for (language, table) in tables {
            guard let format = table["ax.announce.actionsOpened"] else { continue }
            XCTAssertTrue(
                format.contains("%d") && format.contains("%@"),
                "ax.announce.actionsOpened in \(language.rawValue) must include %d and %@ placeholders"
            )
        }

        for key in [
            "ax.announce.bulkModeExited",
            "ax.announce.actionsClosed"
        ] {
            assertResolves(key, origin: "VoiceOverAnnouncementCoordinator")
        }
    }

    func testHomeGettingStartedAIAndVaultKeysResolve() {
        for key in [
            "home.quickActions.openVault",
            "home.hotkeys.ai.tooltip",
            "home.try.aiAction",
            "home.try.aiSample",
            "home.aiSandbox.title",
            "home.aiSandbox.subtitle",
            "home.aiSandbox.action.transform",
            "home.aiSandbox.action.resetSample",
            "home.aiSandbox.action.copy",
            "home.aiSandbox.action.done",
            "home.aiSandbox.action.openPreferences",
            "home.aiSandbox.status.transformed",
            "home.aiSandbox.status.copied",
            "home.aiSandbox.status.reset",
            "home.aiSandbox.editor.axLabel",
            "ai.preview.diff.splitAccessibilityLabel",
            "home.checklist.completed.summary",
            "home.checklist.action.showSteps",
            "home.checklist.action.hideSteps",
            "home.checklist.action.setUp",
            "home.checklist.action.openAIPreferences",
            "home.checklist.step.aiTransform",
            "home.checklist.step.secretVault",
            "home.checklist.ai.status.ready",
            "home.checklist.ai.status.requiresMacOS26",
            "home.checklist.ai.status.localOnly",
            "home.checklist.ai.status.disabled",
            "home.checklist.vault.status.biometryEnabled",
            "home.checklist.vault.status.biometryDisabled",
            "home.checklist.vault.status.passwordEnabled",
            "home.checklist.vault.status.passwordDisabled",
            "home.checklist.vault.status.unavailable",
        ] {
            assertResolves(key, origin: "HomeViewController")
        }

        for formatKey in [
            "home.checklist.ai.status.localOnly",
            "home.checklist.vault.status.biometryEnabled",
            "home.checklist.vault.status.biometryDisabled",
        ] {
            for (language, table) in tables {
                guard let format = table[formatKey] else { continue }
                XCTAssertTrue(
                    format.contains("%@"),
                    "\(formatKey) in \(language.rawValue) must include a %@ placeholder"
                )
            }
        }
    }

    func testAIPreviewDiffModeAndAccessibilityKeysResolve() {
        for key in [
            "ai.preview.mode.unified",
            "ai.preview.mode.split",
            "ai.preview.diff.mode",
            "ai.preview.diff.removed",
            "ai.preview.diff.added",
            "ai.preview.diff.original",
            "ai.preview.diff.transformed",
            "ai.preview.diff.accessibilityLabel",
            "ai.preview.diff.announced.unified",
            "ai.preview.diff.announced.split",
            "ai.preview.announce.showingDiff",
            "ai.preview.announce.showingResult",
            "ai.preview.copied",
            "ai.preview.diff.hunk.badge",
            "ai.preview.diff.hunk.axInsertion",
            "ai.preview.diff.hunk.axDeletion",
            "ai.preview.diff.hunk.axReplacement",
            "ai.panel.searchLabel",
            "ai.panel.customPromptLabel",
            "ai.undo.restored",
            "ai.undo.empty"
        ] {
            assertResolves(key, origin: "AIPreviewPanel")
        }
    }

    /// #180's bulk prefix/suffix sheet and pluralized bulk-delete confirmation. Plural keys are
    /// read through `loc.p`, which falls back to `.other`, so `.other` must exist everywhere.
    func testBulkTriggerSheetAndBulkDeleteKeysResolve() {
        for key in [
            "manager.bulk.prefixSuffix.subtitle",
            "manager.bulk.prefixSuffix.prefixLabel",
            "manager.bulk.prefixSuffix.prefixPlaceholder",
            "manager.bulk.prefixSuffix.suffixLabel",
            "manager.bulk.prefixSuffix.suffixPlaceholder",
            "manager.bulk.prefixSuffix.skipEmpty",
            "manager.bulk.prefixSuffix.skipEmpty.count",
            "manager.bulk.prefixSuffix.previewTitle",
            "manager.bulk.prefixSuffix.previewTitle.noSkip",
            "manager.bulk.prefixSuffix.skipped",
            "manager.bulk.prefixSuffix.noTrigger",
            "manager.bulk.prefixSuffix.applyDisabled",
            "manager.bulk.prefixSuffix.ax.prefix",
            "manager.bulk.prefixSuffix.ax.suffix",
            "manager.bulk.prefixSuffix.ax.preview",
            "manager.bulk.prefixSuffix.apply.other",
            "manager.bulk.delete.confirm.title.other",
            "manager.bulk.delete.confirm.message.other"
        ] {
            assertResolves(key, origin: "BulkTriggerEditSheet / SnippetManagerViewController+Bulk")
        }

        for countKey in [
            "manager.bulk.prefixSuffix.skipEmpty.count",
            "manager.bulk.prefixSuffix.previewTitle.noSkip",
            "manager.bulk.prefixSuffix.apply.other",
            "manager.bulk.delete.confirm.title.other",
            "manager.bulk.delete.confirm.message.other"
        ] {
            for (language, table) in tables {
                guard let format = table[countKey] else { continue }
                XCTAssertTrue(
                    format.contains("%d"),
                    "\(countKey) in \(language.rawValue) must include a %d placeholder"
                )
            }
        }

        for (language, table) in tables {
            guard let format = table["manager.bulk.prefixSuffix.previewTitle"] else { continue }
            XCTAssertTrue(
                format.contains("%1$d") && format.contains("%2$d"),
                "manager.bulk.prefixSuffix.previewTitle in \(language.rawValue) must include %1$d and %2$d"
            )
        }
    }

    func testSnippetManagerAccessibilityCoordinatorKeysResolve() {
        for key in [
            "ax.sidebar.smartView",
            "ax.sidebar.tag",
            "ax.announce.inspector.shown",
            "ax.announce.inspector.hidden",
            "ax.announce.manager.mutationCommitted",
            "ax.announce.manager.undone",
            "ax.announce.manager.redone"
        ] {
            assertResolves(key, origin: "SnippetManagerAccessibilityCoordinator")
        }

        for formatKey in [
            "ax.sidebar.smartView",
            "ax.sidebar.tag",
            "ax.announce.manager.mutationCommitted",
            "ax.announce.manager.undone",
            "ax.announce.manager.redone"
        ] {
            for (language, table) in tables {
                guard let format = table[formatKey] else { continue }
                XCTAssertTrue(
                    format.contains("%@"),
                    "\(formatKey) in \(language.rawValue) must include a %@ placeholder"
                )
            }
        }
    }

    func testExpansionFeedbackPreferenceKeysResolve() {
        for cue in ExpansionSoundCue.allCases {
            assertResolves(cue.localizationKey, origin: "ExpansionSoundCue.\(cue.rawValue)")
        }
        for key in [
            "prefs.general.expansionSound",
            "prefs.general.expansionSound.hint",
            "prefs.general.expansionToast",
            "prefs.general.expansionToast.hint"
        ] {
            assertResolves(key, origin: "GeneralPreferencesViewController")
        }
    }
}
