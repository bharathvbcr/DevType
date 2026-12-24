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
    var attributedDocument: NSAttributedString?
    var rtfdData: Data?

    init(
        title: String,
        triggerKeyword: String,
        replacementText: String,
        attributedDocument: NSAttributedString? = nil,
        rtfdData: Data? = nil
    ) {
        self.title = title
        self.triggerKeyword = triggerKeyword
        self.replacementText = replacementText
        self.attributedDocument = attributedDocument
        self.rtfdData = rtfdData
    }

    init(
        snippet: SnippetModel,
        attributedDocument: NSAttributedString? = nil,
        rtfdData: Data? = nil
    ) {
        self.title = snippet.title
        self.triggerKeyword = snippet.triggerKeyword
        self.replacementText = snippet.replacementText
        self.attributedDocument = attributedDocument
        self.rtfdData = rtfdData
    }

    /// The bytes both snippet editors compare to tell whether a rich-text body was edited. They
    /// are only ever compared, never saved.
    ///
    /// These are the file names and contents of the `.rtfd` package, not its flattened form
    /// (`NSAttributedString.data(from:)`). The flattened form stamps each attachment with the
    /// current time, so an untouched document with an image differed from itself a second later
    /// and the editors reported unsaved changes nobody had made.
    static func rtfdData(from attributedString: NSAttributedString) -> Data? {
        let fullRange = NSRange(location: 0, length: attributedString.length)
        guard let package = try? attributedString.fileWrapper(
            from: fullRange,
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtfd]
        ) else { return nil }
        var bytes = Data()
        appendContents(of: package, named: "", to: &bytes)
        return bytes
    }

    /// Every field is preceded by its length, so two different packages cannot produce the same bytes.
    private static func appendContents(of wrapper: FileWrapper, named name: String, to bytes: inout Data) {
        func append(_ field: Data) {
            withUnsafeBytes(of: UInt64(field.count).littleEndian) { bytes.append(contentsOf: $0) }
            bytes.append(field)
        }
        append(Data(name.utf8))
        if wrapper.isDirectory {
            let children = (wrapper.fileWrappers ?? [:]).sorted { $0.key < $1.key }
            append(Data("directory \(children.count)".utf8))
            for (childName, child) in children {
                appendContents(of: child, named: childName, to: &bytes)
            }
        } else if wrapper.isSymbolicLink {
            append(Data("link".utf8))
            append(Data((wrapper.symbolicLinkDestinationURL?.path ?? "").utf8))
        } else {
            append(Data("file".utf8))
            append(wrapper.regularFileContents ?? Data())
        }
    }

    func trimmedTrigger() -> String {
        triggerKeyword.trimmingCharacters(in: .whitespaces)
    }

    func trimmedTitle() -> String {
        title.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func hasChanges(
        comparedTo baseline: SnippetModel,
        baselineRTFDData: Data? = nil,
        rtfdLoadFailed: Bool = false
    ) -> Bool {
        if title != baseline.title || triggerKeyword != baseline.triggerKeyword {
            return true
        }
        if baseline.isRTFDFormatted {
            if rtfdLoadFailed {
                return false
            }
            if let baselineRTFDData, let rtfdData {
                return rtfdData != baselineRTFDData
            }
            if baselineRTFDData != nil || rtfdData != nil {
                return true
            }
        }
        return replacementText != baseline.replacementText
    }

    /// Produces an updated copy of `baseline` applying this draft's title, trigger, and body.
    func applying(
        to baseline: SnippetModel,
        rtfdPlan: SnippetEditorController.RTFDSavePlan? = nil,
        rtfdLoadFailed: Bool = false,
        loc: LocalizationManager = .shared
    ) -> SnippetModel {
        var updated = baseline
        let effectiveReplacement: String
        if baseline.isRTFDFormatted {
            if case .reuseExisting(let path) = rtfdPlan {
                updated.rtfdPath = path
                effectiveReplacement = rtfdLoadFailed ? baseline.replacementText : replacementText
            } else if rtfdLoadFailed {
                effectiveReplacement = baseline.replacementText
            } else {
                effectiveReplacement = attributedDocument.map(RTFDRichTextCompiler.plainTextFallback(from:))
                    ?? replacementText
            }
        } else {
            effectiveReplacement = replacementText
        }
        let cleanTitle = trimmedTitle()
        updated.title = cleanTitle.isEmpty
            ? SnippetEditorSheet.derivedTitle(from: effectiveReplacement, localization: loc)
            : cleanTitle
        updated.triggerKeyword = trimmedTrigger()
        if updated.triggerKeyword.isEmpty {
            updated.isRegexTrigger = false
            updated.isParameterizedTrigger = false
            updated.triggerAliases = []
        }
        updated.replacementText = effectiveReplacement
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
        groups: [SnippetGroup],
        detectionEnabled: Bool = SnippetStore.isConflictDetectionEnabled
    ) -> SnippetInspectorValidationResult {
        let group = groupID.flatMap { id in groups.first { $0.id == id } }
        let effectiveMode = baseline.resolvedDelimiterMode(in: group)
        let effectiveCaseMode = baseline.resolvedCaseMode(in: group)
        let evaluation = SnippetTriggerAuthoringEvaluator.evaluate(
            rawTrigger: draft.triggerKeyword,
            triggerAliases: draft.trimmedTrigger().isEmpty ? [] : baseline.triggerAliases,
            isCaseSensitive: effectiveCaseMode.isCaseSensitive,
            caseModeOverride: baseline.caseModeOverride,
            requireWordBoundary: effectiveMode.requiresDelimiter,
            delimiterModeOverride: baseline.delimiterModeOverride,
            isRegexTrigger: false,
            enabled: baseline.enabled,
            excludingID: baseline.id,
            groupID: groupID,
            ignoreGroupAffixes: baseline.ignoreGroupAffixes,
            groups: groups,
            detectionEnabled: detectionEnabled,
            invocationMode: baseline.invocationMode
        )

        let triggerValidation: SnippetEditorTriggerValidation
        var bodyIssue: SnippetInspectorValidationResult.InlineBodyIssue?

        if evaluation.validation == .empty, baseline.invocationMode != .searchOnly {
            // Same rule as the editor sheet (PR #516): only a search-only snippet may be blank.
            triggerValidation = .emptySubmitted
        } else if case .tooLong = evaluation.validation {
            triggerValidation = evaluation.validation
        } else if ParameterizedTriggerParser.containsPlaceholderSyntax(evaluation.effectiveTrigger) {
            triggerValidation = .valid
            bodyIssue = .requiresAdvancedEditorForParameterizedTrigger
        } else {
            triggerValidation = evaluation.validation
        }

        if bodyIssue == nil {
            let isUnloadedRTFD = baseline.isRTFDFormatted && draft.attributedDocument == nil
            let hasBodyContent: Bool
            if let attributed = draft.attributedDocument {
                hasBodyContent = attributed.length > 0
            } else {
                hasBodyContent = !draft.replacementText.isEmpty || isUnloadedRTFD
            }
            if !hasBodyContent {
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
    static let expandedWindowDefaultWidth: CGFloat = 1_080
    static let compactWindowDefaultWidth: CGFloat = 920
    static let screenWidthForExpandedDefault: CGFloat = 1_160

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
