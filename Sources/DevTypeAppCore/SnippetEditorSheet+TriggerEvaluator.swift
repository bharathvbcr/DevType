import ExpanderEngine
import Foundation

/// Pure, synchronous trigger evaluator shared by live editor validation, save-time
/// serialization, and inline inspector validation.
///
/// Composes inherited group affixes via `SnippetGroupTree.effectiveTrigger`, enforces regex,
/// length-limit, and parameterized-placeholder rules on the composed trigger, and delegates
/// collision checks to `SnippetTriggerAuthoringValidator.conflict`.
enum SnippetTriggerAuthoringEvaluator {
    struct Result: Equatable {
        let trimmedTrigger: String
        let effectiveTrigger: String
        let isParameterizedTrigger: Bool
        let validation: SnippetEditorTriggerValidation
    }

    /// Resolves the composed effective trigger for a draft using `SnippetGroupTree.effectiveTrigger`,
    /// preserving regex and `ignoreGroupAffixes` opt-outs.
    static func effectiveTrigger(
        rawTrigger: String,
        isRegexTrigger: Bool,
        ignoreGroupAffixes: Bool,
        groupID: UUID?,
        groups: [SnippetGroup]
    ) -> String {
        let trimmed = rawTrigger.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return "" }
        guard let resolvedGroupID = resolvedTargetGroupID(groupID: groupID, in: groups) else {
            return trimmed
        }
        let candidate = SnippetModel(
            title: "Editor draft",
            triggerKeyword: trimmed,
            replacementText: "Editor draft",
            isRegexTrigger: isRegexTrigger,
            ignoreGroupAffixes: ignoreGroupAffixes
        )
        return SnippetGroupTree(groups: groups).effectiveTrigger(for: candidate, in: resolvedGroupID)
    }

    /// Purely evaluates a trigger draft against group affixes, syntax/length rules, and conflicts.
    static func evaluate(
        rawTrigger: String,
        triggerAliases: [String] = [],
        isCaseSensitive: Bool,
        caseModeOverride: CaseMatchingMode? = nil,
        requireWordBoundary: Bool,
        delimiterModeOverride: ExpansionDelimiterMode? = nil,
        isRegexTrigger: Bool = false,
        enabled: Bool = true,
        excludingID: UUID?,
        groupID: UUID?,
        ignoreGroupAffixes: Bool,
        groups: [SnippetGroup],
        detectionEnabled: Bool = SnippetStore.isConflictDetectionEnabled,
        invocationMode: SnippetModel.InvocationMode = .typedAndSearch
    ) -> Result {
        let trimmed = rawTrigger.trimmingCharacters(in: .whitespaces)
        if invocationMode == .searchOnly {
            return Result(
                trimmedTrigger: trimmed,
                effectiveTrigger: "",
                isParameterizedTrigger: false,
                validation: .valid
            )
        }
        guard !trimmed.isEmpty else {
            if isRegexTrigger {
                return Result(
                    trimmedTrigger: "",
                    effectiveTrigger: "",
                    isParameterizedTrigger: false,
                    validation: .invalidRegex(detail: LinearRegexError.emptyPattern.detailDescription)
                )
            }
            if !triggerAliases.isEmpty {
                return Result(
                    trimmedTrigger: "",
                    effectiveTrigger: "",
                    isParameterizedTrigger: false,
                    validation: .emptySubmitted
                )
            }
            return Result(
                trimmedTrigger: "",
                effectiveTrigger: "",
                isParameterizedTrigger: false,
                validation: .empty
            )
        }

        let effective = effectiveTrigger(
            rawTrigger: trimmed,
            isRegexTrigger: isRegexTrigger,
            ignoreGroupAffixes: ignoreGroupAffixes,
            groupID: groupID,
            groups: groups
        )

        if isRegexTrigger {
            if trimmed.count > LinearRegex.maxPatternLength {
                return Result(
                    trimmedTrigger: trimmed,
                    effectiveTrigger: effective,
                    isParameterizedTrigger: false,
                    validation: .tooLong(limit: LinearRegex.maxPatternLength)
                )
            }
            switch LinearRegex.compile(
                pattern: trimmed,
                caseInsensitive: !isCaseSensitive
            ) {
            case .success:
                break
            case .failure(let error):
                let validation: SnippetEditorTriggerValidation = error.isUnsupportedLinearFeature
                    ? .unsupportedRegexFeature(detail: error.detailDescription)
                    : .invalidRegex(detail: error.detailDescription)
                return Result(
                    trimmedTrigger: trimmed,
                    effectiveTrigger: effective,
                    isParameterizedTrigger: false,
                    validation: validation
                )
            }
        } else if effective.count > AbbreviationMatcher.matchableTriggerLimit {
            return Result(
                trimmedTrigger: trimmed,
                effectiveTrigger: effective,
                isParameterizedTrigger: false,
                validation: .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
            )
        }

        // Literal, parameterized and regex triggers are mutually exclusive: with the Regex flag on,
        // braces are regex quantifiers (`\d{2}`), never placeholders.
        var isParameterized = false
        if !isRegexTrigger, ParameterizedTriggerParser.containsPlaceholderSyntax(effective) {
            switch ParameterizedTriggerParser.parse(effective) {
            case .failure(let error):
                return Result(
                    trimmedTrigger: trimmed,
                    effectiveTrigger: effective,
                    isParameterizedTrigger: false,
                    validation: .invalidParameterizedTrigger(error)
                )
            case .success:
                guard requireWordBoundary else {
                    return Result(
                        trimmedTrigger: trimmed,
                        effectiveTrigger: effective,
                        isParameterizedTrigger: false,
                        validation: .parameterizedRequiresDelimiter
                    )
                }
                isParameterized = true
            }
        }

        let activeAliases: [String] = (isRegexTrigger || isParameterized) ? [] : triggerAliases
        if activeAliases.count > SnippetModel.maxTriggerAliases {
            return Result(
                trimmedTrigger: trimmed,
                effectiveTrigger: effective,
                isParameterizedTrigger: isParameterized,
                validation: .tooManyAliases(limit: SnippetModel.maxTriggerAliases)
            )
        }
        var seenDraftTriggers: Set<String> = [effective]
        for alias in activeAliases {
            let effectiveAlias = effectiveTrigger(
                rawTrigger: alias,
                isRegexTrigger: isRegexTrigger,
                ignoreGroupAffixes: ignoreGroupAffixes,
                groupID: groupID,
                groups: groups
            )
            if effectiveAlias.count > AbbreviationMatcher.matchableTriggerLimit {
                return Result(
                    trimmedTrigger: trimmed,
                    effectiveTrigger: effective,
                    isParameterizedTrigger: isParameterized,
                    validation: .tooLong(limit: AbbreviationMatcher.matchableTriggerLimit)
                )
            }
            if !seenDraftTriggers.insert(effectiveAlias).inserted {
                return Result(
                    trimmedTrigger: trimmed,
                    effectiveTrigger: effective,
                    isParameterizedTrigger: isParameterized,
                    validation: .duplicate(trigger: effectiveAlias)
                )
            }
        }

        if let conflict = SnippetTriggerAuthoringValidator.conflict(
            trigger: trimmed,
            triggerAliases: activeAliases,
            caseSensitive: isCaseSensitive,
            caseModeOverride: caseModeOverride,
            requireWordBoundary: requireWordBoundary,
            isRegexTrigger: isRegexTrigger,
            delimiterModeOverride: delimiterModeOverride,
            groupID: groupID,
            enabled: enabled,
            excludingID: excludingID,
            groups: groups,
            detectionEnabled: detectionEnabled,
            isParameterizedTrigger: isParameterized,
            ignoreGroupAffixes: ignoreGroupAffixes
        ) {
            return Result(
                trimmedTrigger: trimmed,
                effectiveTrigger: effective,
                isParameterizedTrigger: isParameterized,
                validation: SnippetEditorTriggerValidation.fromConflict(
                    conflict,
                    fallbackTrigger: effective
                )
            )
        }

        return Result(
            trimmedTrigger: trimmed,
            effectiveTrigger: effective,
            isParameterizedTrigger: isParameterized,
            validation: .valid
        )
    }

    private static func resolvedTargetGroupID(
        groupID: UUID?,
        in groups: [SnippetGroup]
    ) -> UUID? {
        if let groupID, groups.contains(where: { $0.id == groupID }) {
            return groupID
        }
        return groups.first(where: \.enabled)?.id ?? groups.first?.id
    }
}
