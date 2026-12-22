import ExpanderEngine

// MARK: - Unified Snippet Editor Validation & Save State Machine

/// Structured live and submit-time validation state for the trigger field.
enum SnippetEditorTriggerValidation: Equatable {
    /// Empty trigger — valid for search-only snippets; no typed abbreviation will expand.
    case empty
    /// Submit was attempted with a disallowed empty trigger (for example, aliases without a primary trigger).
    case emptySubmitted
    /// Trigger is non-empty, within the matcher's length cap, and conflict-free.
    case valid
    /// Trigger exceeds `AbbreviationMatcher.matchableTriggerLimit`.
    case tooLong(limit: Int)
    /// Snippet has more trigger aliases than `SnippetModel.maxTriggerAliases`.
    case tooManyAliases(limit: Int)
    /// Exact duplicate of an existing snippet trigger.
    case duplicate(trigger: String)
    /// Overlaps an existing trigger when case sensitivity is ignored.
    case caseShadow(trigger: String)
    /// Shorter immediate trigger shadows one or more longer triggers.
    case prefixShadow(trigger: String, blocked: String)
    /// Regex pattern uses a backtracking feature unsupported by the linear-time engine.
    case unsupportedRegexFeature(detail: String)
    /// Regex pattern has invalid syntax or exceeds compilation limits.
    case invalidRegex(detail: String)
    /// Parameterized trigger has invalid placeholder syntax.
    case invalidParameterizedTrigger(ParameterizedTriggerError)
    /// Parameterized trigger requires a trailing delimiter mode (not immediate).
    case parameterizedRequiresDelimiter

    var isValid: Bool {
        self == .valid || self == .empty
    }

    var isError: Bool {
        switch self {
        case .empty, .valid:
            return false
        case .emptySubmitted, .tooLong, .tooManyAliases, .duplicate, .caseShadow, .prefixShadow,
             .unsupportedRegexFeature, .invalidRegex,
             .invalidParameterizedTrigger, .parameterizedRequiresDelimiter:
            return true
        }
    }

    func errorMessage(loc: LocalizationManager) -> String? {
        switch self {
        case .empty, .valid:
            return nil
        case .emptySubmitted:
            return loc.s("editor.error.emptyTrigger")
        case .tooLong(let limit):
            return loc.s("editor.error.tooLong", limit)
        case .tooManyAliases(let limit):
            return loc.s("editor.error.tooManyAliases", limit)
        case .duplicate(let trigger):
            return loc.s("editor.error.conflict.duplicate", trigger)
        case .caseShadow(let trigger):
            return loc.s("editor.error.conflict.caseShadow", trigger)
        case .prefixShadow(let trigger, let blocked):
            return loc.s("editor.error.conflict.prefixShadow", trigger, blocked)
        case .unsupportedRegexFeature(let detail):
            return loc.s("editor.error.regex.unsupported", detail)
        case .invalidRegex(let detail):
            return loc.s("editor.error.regex.invalid", detail)
        case .invalidParameterizedTrigger(let error):
            switch error {
            case .missingPrefix:
                return loc.s(
                    "editor.error.parameterized.missingPrefix",
                    ParameterizedTriggerTemplate.minimumPrefixLength
                )
            case .missingSlot:
                return loc.s("editor.error.parameterized.missingSlot")
            case .tooManySlots(let max):
                return loc.s("editor.error.parameterized.tooManySlots", max)
            case .unbalancedBraces:
                return loc.s("editor.error.parameterized.unbalancedBraces")
            case .malformedPlaceholder(let raw):
                return loc.s("editor.error.parameterized.malformed", raw)
            case .unknownSlotKind(let kind):
                return loc.s("editor.error.parameterized.unknownKind", kind)
            case .duplicateSlotName(let name):
                return loc.s("editor.error.parameterized.duplicateName", name)
            case .adjacentSlots:
                return loc.s("editor.error.parameterized.adjacentSlots")
            }
        case .parameterizedRequiresDelimiter:
            return loc.s("editor.error.parameterized.requiresDelimiter")
        }
    }

    static func fromConflict(
        _ conflict: SnippetStore.TriggerConflict,
        fallbackTrigger: String
    ) -> SnippetEditorTriggerValidation {
        switch conflict.kind {
        case .emptyTrigger:
            return .emptySubmitted
        case .duplicateTrigger:
            return .duplicate(trigger: conflict.trigger)
        case .caseShadow:
            return .caseShadow(trigger: conflict.trigger)
        case .prefixShadow:
            return .prefixShadow(
                trigger: conflict.trigger,
                blocked: conflict.blockedTriggerSummary ?? fallbackTrigger
            )
        }
    }
}

/// Validation state for the replacement composer / custom AI instructions.
enum SnippetEditorBodyValidation: Equatable {
    case valid
    case emptyReplacement
    case missingCustomInstructions

    var isValid: Bool {
        self == .valid
    }

    func errorMessage(loc: LocalizationManager) -> String? {
        switch self {
        case .valid:
            return nil
        case .emptyReplacement:
            return loc.s("editor.error.emptyReplacement")
        case .missingCustomInstructions:
            return loc.s("editor.error.customInstructions")
        }
    }
}

/// Async persistence lifecycle for the snippet editor sheet.
enum SnippetEditorSavePhase: Equatable {
    case idle
    case saving
    case failed(String)

    var isSaving: Bool {
        self == .saving
    }

    var footerErrorMessage: String? {
        switch self {
        case .idle, .saving:
            return nil
        case .failed(let message):
            return message.isEmpty ? nil : message
        }
    }
}

/// Target control for focus routing and attention feedback on submit validation failure.
enum SnippetEditorFocusTarget: Equatable {
    case triggerField
    case replacementView
}

/// Inputs that drive `SnippetEditorFormState` transitions.
enum SnippetEditorFormAction: Equatable {
    case triggerEvaluated(SnippetEditorTriggerValidation)
    case bodyEdited
    case aiTransformChanged
    case imageAttachmentChanged(hasImage: Bool)
    case submitAttempted(
        triggerValidation: SnippetEditorTriggerValidation,
        hasImage: Bool,
        replacement: String,
        aiTransformKind: AITransformKind?,
        invocationMode: SnippetModel.InvocationMode = .typedAndSearch
    )
    case saveCompleted
    case saveFailed(String)
    case rollbackFailed(String)
}

/// Pure value-type state machine owning trigger validation, body validation, save phase,
/// focus routing, and deduplicated VoiceOver announcements with zero `NSWindow` dependencies.
struct SnippetEditorFormState: Equatable {
    var triggerValidation: SnippetEditorTriggerValidation = .empty
    var bodyValidation: SnippetEditorBodyValidation = .valid
    var savePhase: SnippetEditorSavePhase = .idle
    var focusTarget: SnippetEditorFocusTarget?
    var shakeTarget: SnippetEditorFocusTarget?
    var pendingAnnouncement: String?
    private(set) var lastAnnouncedMessage: String?

    var isTriggerValid: Bool {
        triggerValidation.isValid
    }

    var isSaving: Bool {
        savePhase.isSaving
    }

    var isSaveEnabled: Bool {
        triggerValidation.isValid && !savePhase.isSaving
    }

    var isCancelEnabled: Bool {
        !savePhase.isSaving
    }

    var areControlsEditable: Bool {
        !savePhase.isSaving
    }

    var footerErrorMessage: String? {
        savePhase.footerErrorMessage
    }

    func triggerErrorMessage(loc: LocalizationManager) -> String? {
        triggerValidation.errorMessage(loc: loc)
    }

    func bodyErrorMessage(loc: LocalizationManager) -> String? {
        bodyValidation.errorMessage(loc: loc)
    }

    mutating func reduce(_ action: SnippetEditorFormAction, loc: LocalizationManager) {
        focusTarget = nil
        shakeTarget = nil
        pendingAnnouncement = nil

        switch action {
        case .triggerEvaluated(let validation):
            guard !savePhase.isSaving else { return }
            triggerValidation = validation
            clearFailedSavePhaseIfNeeded()
            if let message = validation.errorMessage(loc: loc) {
                enqueueAnnouncement(message)
            } else {
                resetAnnouncementTrackingIfClean()
            }

        case .bodyEdited:
            guard !savePhase.isSaving else { return }
            if !bodyValidation.isValid {
                bodyValidation = .valid
            }
            clearFailedSavePhaseIfNeeded()
            resetAnnouncementTrackingIfClean()

        case .aiTransformChanged:
            guard !savePhase.isSaving else { return }
            if bodyValidation == .emptyReplacement || bodyValidation == .missingCustomInstructions {
                bodyValidation = .valid
            }
            clearFailedSavePhaseIfNeeded()
            resetAnnouncementTrackingIfClean()

        case .imageAttachmentChanged(let hasImage):
            guard !savePhase.isSaving else { return }
            if hasImage, bodyValidation == .emptyReplacement {
                bodyValidation = .valid
            }
            clearFailedSavePhaseIfNeeded()
            resetAnnouncementTrackingIfClean()

        case .submitAttempted(
            let evaluatedTrigger,
            let hasImage,
            let replacement,
            let aiTransformKind,
            let invocationMode
        ):
            guard !savePhase.isSaving else { return }
            clearFailedSavePhaseIfNeeded()

            let resolvedTrigger: SnippetEditorTriggerValidation
            if evaluatedTrigger == .empty {
                resolvedTrigger = invocationMode == .searchOnly ? .valid : .emptySubmitted
            } else {
                resolvedTrigger = evaluatedTrigger
            }
            triggerValidation = resolvedTrigger

            if let triggerError = resolvedTrigger.errorMessage(loc: loc) {
                focusTarget = .triggerField
                shakeTarget = .triggerField
                enqueueAnnouncement(triggerError)
                return
            }

            switch aiTransformKind {
            case .some(.custom):
                if AIActionSelection.normalized(replacement) == nil {
                    bodyValidation = .missingCustomInstructions
                    focusTarget = .replacementView
                    shakeTarget = .replacementView
                    if let bodyError = bodyValidation.errorMessage(loc: loc) {
                        enqueueAnnouncement(bodyError)
                    }
                    return
                }
            case .some:
                // Built-in AI transforms operate on the active selection and need no replacement body.
                break
            case .none:
                if !hasImage, replacement.isEmpty {
                    bodyValidation = .emptyReplacement
                    focusTarget = .replacementView
                    shakeTarget = .replacementView
                    if let bodyError = bodyValidation.errorMessage(loc: loc) {
                        enqueueAnnouncement(bodyError)
                    }
                    return
                }
            }

            bodyValidation = .valid
            savePhase = .saving
            enqueueAnnouncement(loc.s("editor.saving"))

        case .saveCompleted:
            savePhase = .idle
            lastAnnouncedMessage = nil

        case .saveFailed(let message):
            savePhase = .failed(message)
            enqueueAnnouncement(message)

        case .rollbackFailed(let message):
            savePhase = .failed(message)
            enqueueAnnouncement(message)
        }
    }

    mutating func consumeTransientEffects() {
        focusTarget = nil
        shakeTarget = nil
        pendingAnnouncement = nil
    }

    private mutating func clearFailedSavePhaseIfNeeded() {
        if case .failed = savePhase {
            savePhase = .idle
        }
    }

    private mutating func enqueueAnnouncement(_ message: String) {
        guard !message.isEmpty, message != lastAnnouncedMessage else { return }
        lastAnnouncedMessage = message
        pendingAnnouncement = message
    }

    private mutating func resetAnnouncementTrackingIfClean() {
        if !triggerValidation.isError,
           bodyValidation.isValid,
           !savePhase.isSaving,
           savePhase.footerErrorMessage == nil {
            lastAnnouncedMessage = nil
        }
    }
}
