import AppKit
import ExpanderEngine

/// Why a snippet is displayed read-only in the Snippet Manager inline inspector.
enum SnippetInspectorReadOnlyReason: Equatable {
    case secret
    case image
    case markdown
    case fillIns
    case regexTrigger
    case parameterizedTrigger
    case executableScript
    case aiTransform

    var localizationKey: String {
        switch self {
        case .secret: return "inspector.readonly.secret"
        case .image: return "inspector.readonly.image"
        case .markdown: return "inspector.readonly.markdown"
        case .fillIns: return "inspector.readonly.fillIns"
        case .regexTrigger: return "inspector.readonly.regexTrigger"
        case .parameterizedTrigger: return "inspector.readonly.parameterizedTrigger"
        case .executableScript: return "inspector.readonly.executableScript"
        case .aiTransform: return "inspector.readonly.aiTransform"
        }
    }
}

/// Whether a snippet may be edited directly inside `SnippetInspectorPaneController`.
enum SnippetInspectorEditability: Equatable {
    case editable
    case readOnly(SnippetInspectorReadOnlyReason)

    var isEditable: Bool {
        self == .editable
    }

    var readOnlyReason: SnippetInspectorReadOnlyReason? {
        switch self {
        case .editable:
            return nil
        case .readOnly(let reason):
            return reason
        }
    }
}

/// Pure policy deciding which snippets are inline-editable versus read-only in the inspector.
enum SnippetInspectorPolicy {
    static func editability(for snippet: SnippetModel) -> SnippetInspectorEditability {
        if snippet.isSecret {
            return .readOnly(.secret)
        }
        if snippet.isImageSnippet {
            return .readOnly(.image)
        }
        if !snippet.aiTransform.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .readOnly(.aiTransform)
        }
        if snippet.isMarkdownFormatted {
            return .readOnly(.markdown)
        }
        if snippet.isRegexTrigger {
            return .readOnly(.regexTrigger)
        }
        if snippet.isParameterizedTrigger {
            return .readOnly(.parameterizedTrigger)
        }
        if ScriptMacroExtractor.containsExecutableMacros(snippet.replacementText) {
            return .readOnly(.executableScript)
        }
        let tokens = MacroParser.parse(snippet.replacementText)
        if MacroParser.hasFillIns(tokens) {
            return .readOnly(.fillIns)
        }
        return .editable
    }
}

/// Pure draft representation of the inline-editable fields in `SnippetInspectorPaneController`.
struct SnippetInspectorDraft: Equatable {
    var title: String
    var triggerKeyword: String
    var replacementText: String

    init(title: String, triggerKeyword: String, replacementText: String) {
        self.title = title
        self.triggerKeyword = triggerKeyword
        self.replacementText = replacementText
    }

    init(snippet: SnippetModel) {
        self.title = snippet.title
        self.triggerKeyword = snippet.triggerKeyword
        self.replacementText = snippet.replacementText
    }

    func trimmedTrigger() -> String {
        triggerKeyword.trimmingCharacters(in: .whitespaces)
    }

    func trimmedTitle() -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasChanges(comparedTo baseline: SnippetModel) -> Bool {
        title != baseline.title
            || triggerKeyword != baseline.triggerKeyword
            || replacementText != baseline.replacementText
    }

    /// Produces an updated copy of `baseline` applying this draft's title, trigger, and body.
    func applying(to baseline: SnippetModel, loc: LocalizationManager = .shared) -> SnippetModel {
        var updated = baseline
        let cleanTitle = trimmedTitle()
        updated.title = cleanTitle.isEmpty
            ? SnippetEditorSheet.derivedTitle(from: replacementText, localization: loc)
            : cleanTitle
        updated.triggerKeyword = trimmedTrigger()
        updated.replacementText = replacementText
        updated.updatedAt = Date()
        return updated
    }
}

/// Validation result for an inline inspector edit, preserving parity with `SnippetEditorSheet`.
struct SnippetInspectorValidationResult: Equatable {
    enum InlineBodyIssue: Equatable {
        case emptyReplacement
        case requiresAdvancedEditorForScripts
        case requiresAdvancedEditorForFillIns
        case requiresAdvancedEditorForParameterizedTrigger

        func errorMessage(loc: LocalizationManager) -> String {
            switch self {
            case .emptyReplacement:
                return loc.s("editor.error.emptyReplacement")
            case .requiresAdvancedEditorForScripts:
                return loc.s("inspector.error.scriptRequiresAdvanced")
            case .requiresAdvancedEditorForFillIns:
                return loc.s("inspector.error.fillInRequiresAdvanced")
            case .requiresAdvancedEditorForParameterizedTrigger:
                return loc.s("inspector.error.parameterizedRequiresAdvanced")
            }
        }
    }

    let triggerValidation: SnippetEditorTriggerValidation
    let bodyIssue: InlineBodyIssue?

    var isValid: Bool {
        triggerValidation.isValid && bodyIssue == nil
    }

    func triggerErrorMessage(loc: LocalizationManager) -> String? {
        triggerValidation.errorMessage(loc: loc)
    }

    func bodyErrorMessage(loc: LocalizationManager) -> String? {
        bodyIssue?.errorMessage(loc: loc)
    }
}

/// Pure validator matching `SnippetEditorSheet`'s trigger conflict and empty-body rules.
enum SnippetInspectorValidator {
    static func validate(
        draft: SnippetInspectorDraft,
        baseline: SnippetModel,
        groupID: UUID?,
        groups: [SnippetGroup]
    ) -> SnippetInspectorValidationResult {
        let trigger = draft.trimmedTrigger()
        let effectiveTrigger: String
        if let groupID, !trigger.isEmpty {
            var candidate = baseline
            candidate.triggerKeyword = trigger
            effectiveTrigger = SnippetGroupTree(groups: groups).effectiveTrigger(
                for: candidate,
                in: groupID
            )
        } else {
            effectiveTrigger = trigger
        }
        let triggerValidation: SnippetEditorTriggerValidation
        var bodyIssue: SnippetInspectorValidationResult.InlineBodyIssue?

        if trigger.isEmpty {
            triggerValidation = .emptySubmitted
        } else if effectiveTrigger.count > AbbreviationMatcher.matchableTriggerLimit {
            triggerValidation = .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
        } else if ParameterizedTriggerParser.containsPlaceholderSyntax(effectiveTrigger) {
            triggerValidation = .valid
            bodyIssue = .requiresAdvancedEditorForParameterizedTrigger
        } else {
            let group = groupID.flatMap { id in groups.first { $0.id == id } }
            let effectiveMode = baseline.resolvedDelimiterMode(in: group)
            if let conflict = SnippetTriggerAuthoringValidator.conflict(
                trigger: trigger,
                caseSensitive: baseline.isCaseSensitive,
                requireWordBoundary: effectiveMode.requiresDelimiter,
                isRegexTrigger: false,
                delimiterModeOverride: baseline.delimiterModeOverride,
                groupID: groupID,
                enabled: baseline.enabled,
                excludingID: baseline.id,
                groups: groups,
                isParameterizedTrigger: false,
                ignoreGroupAffixes: baseline.ignoreGroupAffixes
            ) {
                triggerValidation = SnippetEditorTriggerValidation.fromConflict(
                    conflict,
                    fallbackTrigger: effectiveTrigger
                )
            } else {
                triggerValidation = .valid
            }
        }

        if bodyIssue == nil {
            if draft.replacementText.isEmpty {
                bodyIssue = .emptyReplacement
            } else if ScriptMacroExtractor.containsExecutableMacros(draft.replacementText) {
                bodyIssue = .requiresAdvancedEditorForScripts
            } else if MacroParser.hasFillIns(MacroParser.parse(draft.replacementText)) {
                bodyIssue = .requiresAdvancedEditorForFillIns
            }
        }

        return SnippetInspectorValidationResult(
            triggerValidation: triggerValidation,
            bodyIssue: bodyIssue
        )
    }
}

/// How the Snippet Manager hosts `SnippetInspectorPaneController` for the current window width.
enum SnippetInspectorPresentationMode: Equatable {
    case hidden
    case docked
    case popover
}

/// Layout and persistence constants for the Snippet Manager inspector column.
enum SnippetInspectorLayoutPolicy {
    static let defaultsKey = "DevType.SnippetManager.inspectorVisible"
    static let inspectorWidth: CGFloat = 310
    static let autoCollapseThreshold: CGFloat = 940
    static let expandedWindowDefaultWidth: CGFloat = 1080
    static let compactWindowDefaultWidth: CGFloat = 920
    static let screenWidthForExpandedDefault: CGFloat = 1160

    static func loadPersistedVisibility(defaults: UserDefaults = .standard) -> Bool {
        if defaults.object(forKey: defaultsKey) == nil {
            return true
        }
        return defaults.bool(forKey: defaultsKey)
    }

    static func savePersistedVisibility(_ visible: Bool, defaults: UserDefaults = .standard) {
        defaults.set(visible, forKey: defaultsKey)
    }

    static func shouldShowInspector(userWantsVisible: Bool, windowWidth: CGFloat) -> Bool {
        userWantsVisible && windowWidth >= autoCollapseThreshold
    }

    static func presentationMode(
        userWantsVisible: Bool,
        windowWidth: CGFloat
    ) -> SnippetInspectorPresentationMode {
        guard userWantsVisible else { return .hidden }
        return windowWidth >= autoCollapseThreshold ? .docked : .popover
    }

    static func defaultWindowWidth(visibleScreenWidth: CGFloat?) -> CGFloat {
        guard let visibleScreenWidth else { return compactWindowDefaultWidth }
        return visibleScreenWidth >= screenWidthForExpandedDefault
            ? expandedWindowDefaultWidth
            : compactWindowDefaultWidth
    }
}
