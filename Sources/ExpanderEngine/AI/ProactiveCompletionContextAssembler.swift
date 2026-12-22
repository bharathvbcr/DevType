import ApplicationServices
import Foundation

/// A non-secret local snippet excerpt used to ground proactive completions.
public struct ProactiveCompletionSnippetHint: Equatable, Sendable {
    public let trigger: String
    public let body: String

    public init(trigger: String, body: String) {
        self.trigger = trigger
        self.body = body
    }
}

/// Bounded, RAM-only grounding context assembled off the tap thread for proactive completion.
public struct ProactiveCompletionContext: Equatable, Sendable {
    public let typedTail: String
    public let axPrefix: String?
    public let effectivePrefix: String
    public let bundleID: String?
    public let windowTitle: String?
    public let browserURL: String?
    public let snippetHints: [ProactiveCompletionSnippetHint]
    public let repetitionHints: [String]

    public init(
        typedTail: String,
        axPrefix: String? = nil,
        effectivePrefix: String,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        snippetHints: [ProactiveCompletionSnippetHint] = [],
        repetitionHints: [String] = []
    ) {
        self.typedTail = typedTail
        self.axPrefix = axPrefix
        self.effectivePrefix = effectivePrefix
        self.bundleID = bundleID
        self.windowTitle = windowTitle
        self.browserURL = browserURL
        self.snippetHints = snippetHints
        self.repetitionHints = repetitionHints
    }
}

/// Assembles a bounded `ProactiveCompletionContext` off `TapRunLoopThread` from the RAM-only
/// 512-character buffer, cached `FrontmostContext`, non-secret local snippets, recent
/// repetition candidates, and optional bounded AX prefix enrichment.
public struct ProactiveCompletionContextAssembler: Sendable {
    public static let maxPrefixCharacters = 512
    public static let maxSnippetHints = 3
    public static let maxSnippetBodyCharacters = 160
    public static let maxRepetitionHints = 2

    private let axPrefixReader: @Sendable (pid_t?) -> String?

    public init(
        axPrefixReader: @escaping @Sendable (pid_t?) -> String? = ProactiveCompletionContextAssembler.readAXPrefixBeforeCaret
    ) {
        self.axPrefixReader = axPrefixReader
    }

    public func assemble(
        typedTail: String,
        frontmostContext: EventTapEngine.FrontmostContext,
        snippets: [SnippetModel],
        repetitionCandidates: [String] = [],
        allowAXEnrichment: Bool = true
    ) -> ProactiveCompletionContext {
        let boundedTypedTail = String(typedTail.suffix(Self.maxPrefixCharacters))
        let rawAXPrefix = allowAXEnrichment ? axPrefixReader(frontmostContext.processID) : nil
        let boundedAXPrefix = rawAXPrefix.flatMap { text -> String? in
            return text.isEmpty ? nil : String(text.suffix(Self.maxPrefixCharacters))
        }

        let effectivePrefix: String
        if let boundedAXPrefix, !boundedAXPrefix.isEmpty {
            if boundedTypedTail.isEmpty || boundedAXPrefix.hasSuffix(boundedTypedTail) {
                effectivePrefix = boundedAXPrefix
            } else {
                effectivePrefix = boundedTypedTail
            }
        } else {
            effectivePrefix = boundedTypedTail
        }

        let snippetHints = Self.selectSnippetHints(
            for: effectivePrefix,
            bundleID: frontmostContext.bundleID,
            snippets: snippets
        )
        let repetitionHints = Self.selectRepetitionHints(
            for: effectivePrefix,
            candidates: repetitionCandidates
        )

        return ProactiveCompletionContext(
            typedTail: boundedTypedTail,
            axPrefix: boundedAXPrefix,
            effectivePrefix: effectivePrefix,
            bundleID: frontmostContext.bundleID,
            windowTitle: frontmostContext.windowTitle,
            browserURL: frontmostContext.browserURL,
            snippetHints: snippetHints,
            repetitionHints: repetitionHints
        )
    }

    /// Reads up to 512 characters immediately preceding the caret via Accessibility using
    /// `AXContextChecker.messagingTimeoutSeconds` (50 ms). Must never be called on `TapRunLoopThread`.
    public static func readAXPrefixBeforeCaret(expectedPID: pid_t?) -> String? {
        guard !AXContextChecker.isSecureEventInputEnabledLive(),
              AXContextChecker.shared.isProcessTrusted() else {
            return nil
        }

        let systemWide = AXUIElementCreateSystemWide()
        AXContextChecker.applyMessagingTimeout(to: systemWide)
        var focusedRef: CFTypeRef?
        let focusError = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedRef
        )
        guard focusError == .success, let focusedRef else { return nil }
        // swiftlint:disable:next force_cast
        let element = focusedRef as! AXUIElement
        AXContextChecker.applyMessagingTimeout(to: element)

        if let expectedPID, expectedPID > 0 {
            var elementPID: pid_t = 0
            if AXUIElementGetPid(element, &elementPID) == .success, elementPID != expectedPID {
                return nil
            }
        }

        var roleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &roleRef)
        var subroleRef: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef)
        if AXContextChecker.isSecureFieldRole(
            role: roleRef as? String,
            subrole: subroleRef as? String
        ) {
            return nil
        }

        var valueRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
              let fullText = valueRef as? String,
              !fullText.isEmpty else {
            return nil
        }

        var rangeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
                  element,
                  kAXSelectedTextRangeAttribute as CFString,
                  &rangeRef
              ) == .success,
              let rangeRef else {
            return nil
        }
        // swiftlint:disable:next force_cast
        let axRange = rangeRef as! AXValue
        var cfRange = CFRange(location: 0, length: 0)
        guard AXValueGetValue(axRange, .cfRange, &cfRange), cfRange.location > 0 else {
            return nil
        }

        let utf16View = fullText.utf16
        let caretUTF16 = min(cfRange.location, utf16View.count)
        guard caretUTF16 > 0 else { return nil }
        let startUTF16 = max(0, caretUTF16 - maxPrefixCharacters)
        let startIdx = utf16View.index(utf16View.startIndex, offsetBy: startUTF16)
        let endIdx = utf16View.index(utf16View.startIndex, offsetBy: caretUTF16)
        guard let slice = String(utf16View[startIdx..<endIdx]) else {
            return nil
        }
        return String(slice.suffix(maxPrefixCharacters))
    }

    // MARK: - Grounding selection

    private static func selectSnippetHints(
        for prefix: String,
        bundleID: String?,
        snippets: [SnippetModel]
    ) -> [ProactiveCompletionSnippetHint] {
        let queryTokens = tokenize(String(prefix.suffix(160)))
        guard !queryTokens.isEmpty else { return [] }

        var scored: [(score: Int, hint: ProactiveCompletionSnippetHint)] = []
        for snippet in snippets {
            guard snippet.enabled,
                  !snippet.isSecret,
                  !snippet.isAITransformSnippet,
                  !snippet.isImageSnippet else {
                continue
            }
            guard snippetMatchesAppScope(snippet, bundleID: bundleID) else {
                continue
            }
            let body = snippet.replacementText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !body.isEmpty else { continue }

            let candidateTokens = tokenize("\(snippet.triggerKeyword) \(snippet.title) \(snippet.label) \(body)")
            let overlap = queryTokens.intersection(candidateTokens).count
            guard overlap > 0 else { continue }

            let boundedBody = String(body.prefix(maxSnippetBodyCharacters))
            let hint = ProactiveCompletionSnippetHint(
                trigger: snippet.triggerKeyword,
                body: boundedBody
            )
            scored.append((overlap, hint))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.hint.trigger < rhs.hint.trigger
            }
            .prefix(maxSnippetHints)
            .map(\.hint)
    }

    private static func snippetMatchesAppScope(_ snippet: SnippetModel, bundleID: String?) -> Bool {
        if !snippet.excludeApps.isEmpty, let bundleID, !bundleID.isEmpty {
            if snippet.excludeApps.contains(where: { $0.caseInsensitiveCompare(bundleID) == .orderedSame }) {
                return false
            }
        }
        if !snippet.includeApps.isEmpty {
            guard let bundleID, !bundleID.isEmpty else { return false }
            return snippet.includeApps.contains { $0.caseInsensitiveCompare(bundleID) == .orderedSame }
        }
        return true
    }

    private static func selectRepetitionHints(
        for prefix: String,
        candidates: [String]
    ) -> [String] {
        let queryTokens = tokenize(String(prefix.suffix(120)))
        guard !queryTokens.isEmpty else { return [] }

        var scored: [(score: Int, phrase: String)] = []
        for raw in candidates {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let overlap = queryTokens.intersection(tokenize(trimmed)).count
            guard overlap > 0 else { continue }
            scored.append((overlap, String(trimmed.prefix(maxSnippetBodyCharacters))))
        }

        return scored
            .sorted { lhs, rhs in
                if lhs.score != rhs.score { return lhs.score > rhs.score }
                return lhs.phrase < rhs.phrase
            }
            .prefix(maxRepetitionHints)
            .map(\.phrase)
    }

    private static func tokenize(_ text: String) -> Set<String> {
        let parts = text
            .lowercased()
            .split { !$0.isLetter && !$0.isNumber }
            .map(String.init)
            .filter { $0.count >= 3 }
        return Set(parts)
    }
}
