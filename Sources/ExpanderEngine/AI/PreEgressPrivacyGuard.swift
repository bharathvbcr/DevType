import Foundation

/// Deterministic, local-only pre-egress privacy guard for cloud AI transforms.
///
/// Runs exclusively before `.cloud` backend dispatch (on-device backends bypass this guard
/// completely so local latency stays unchanged). Never writes plaintext secrets, matched PII,
/// or raw user selections to OSLog or `AIDiagnosticsStore`.
public enum PreEgressPrivacyGuard {

    /// Category of PII replaced with a deterministic placeholder prior to cloud egress.
    public enum PIICategory: String, Equatable, Sendable {
        case email = "EMAIL"
        case phone = "PHONE"
        case paymentCard = "CARD"
        case governmentID = "GOV_ID"
    }

    /// Holds deterministic placeholder mappings for a single cloud AI request so streamed
    /// and final outputs can restore the user's original PII locally.
    public struct RedactionContext: Equatable, Sendable {
        /// Text safe to send to a `.cloud` backend (all detected PII replaced with placeholders).
        public let redactedText: String
        /// Optional custom instructions after PII redaction (if provided).
        public let redactedCustomInstructions: String?
        /// Number of distinct PII items redacted across input and custom instructions.
        public let redactedCount: Int
        /// Ordered mapping from deterministic placeholder (e.g. `[[DT_EMAIL_1]]`) to original value.
        public let placeholderToOriginal: [String: String]

        public init(
            redactedText: String,
            redactedCustomInstructions: String? = nil,
            redactedCount: Int = 0,
            placeholderToOriginal: [String: String] = [:]
        ) {
            self.redactedText = redactedText
            self.redactedCustomInstructions = redactedCustomInstructions
            self.redactedCount = redactedCount
            self.placeholderToOriginal = placeholderToOriginal
        }

        /// Restores deterministic placeholders in `output`.
        ///
        /// When `isFinal` is `true`, first repairs placeholders the model only reformatted (case,
        /// brackets, escaped underscores), then verifies that every placeholder introduced into
        /// the input survived and no malformed `[[DT_...` fragment remains. If a cloud model
        /// dropped or altered a placeholder, `placeholderIntegrityWarning` is `true` so the UI
        /// can alert the user instead of silently injecting corrupted text.
        ///
        /// When `isFinal` is `false`, a placeholder still arriving at the end is held back.
        public func restore(_ output: String, isFinal: Bool) -> RestorationResult {
            guard !placeholderToOriginal.isEmpty else {
                return RestorationResult(text: output, placeholderIntegrityWarning: false)
            }
            let intact = isFinal ? repairingPlaceholders(in: output) : output
            var restored = intact
            var missingPlaceholder = false
            // Sort longest-first for deterministic replacement order.
            let sortedKeys = placeholderToOriginal.keys.sorted { lhs, rhs in
                if lhs.count != rhs.count { return lhs.count > rhs.count }
                return lhs < rhs
            }
            for placeholder in sortedKeys {
                guard let original = placeholderToOriginal[placeholder] else { continue }
                if restored.contains(placeholder) {
                    restored = restored.replacingOccurrences(of: placeholder, with: original)
                } else if isFinal, redactedText.contains(placeholder) {
                    missingPlaceholder = true
                }
            }
            if !isFinal,
               let opening = restored.range(of: "[[", options: .backwards),
               sortedKeys.contains(where: { $0.hasPrefix(restored[opening.lowerBound...]) }) {
                restored = String(restored[..<opening.lowerBound])
            }
            let hasCorruptedFragment = isFinal && containsAlteredPlaceholderFragment(in: intact)
            return RestorationResult(
                text: restored,
                placeholderIntegrityWarning: missingPlaceholder || hasCorruptedFragment,
                containsDamagedPlaceholder: hasCorruptedFragment
            )
        }

        /// `text` without the placeholders themselves: what the author or the model wrote.
        private func removingPlaceholders(from text: String) -> String {
            placeholderToOriginal.keys.reduce(text) { $0.replacingOccurrences(of: $1, with: "") }
        }

        private var authoredText: String {
            removingPlaceholders(from: redactedText + "\n" + (redactedCustomInstructions ?? ""))
        }

        /// Puts back the exact form of a placeholder whose category and number are still legible.
        private func repairingPlaceholders(in output: String) -> String {
            guard output.range(of: "DT", options: .caseInsensitive) != nil else { return output }
            // Without the backslashes, because Markdown also writes the name as `DT\_EMAIL\_1`.
            let authored = authoredText.replacingOccurrences(of: "\\", with: "")
            var repaired = output
            for placeholder in placeholderToOriginal.keys {
                let name = placeholder.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                // The author's own word for something else.
                guard authored.range(of: name, options: .caseInsensitive) == nil else { continue }
                let pattern = #"(?<![A-Za-z0-9_])(?:\\?[\[{［【]){0,2}"#
                    + name.replacingOccurrences(of: "_", with: #"\\?_"#)
                    + #"(?![A-Za-z0-9_])(?:\\?[\]}］】]){0,2}"#
                repaired = repaired
                    .components(separatedBy: placeholder)
                    .map {
                        $0.replacingOccurrences(
                            of: pattern,
                            with: placeholder,
                            options: [.regularExpression, .caseInsensitive]
                        )
                    }
                    .joined(separator: placeholder)
            }
            return repaired
        }

        /// Checked before the originals go back in, and ignoring markers the author used, because
        /// `DT_EMAIL_HOST` in the selection is not damage.
        private func containsAlteredPlaceholderFragment(in output: String) -> Bool {
            let remaining = removingPlaceholders(from: output)
            let authored = authoredText
            return ["DT_EMAIL", "DT_PHONE", "DT_CARD", "DT_GOV_ID", "[[DT_"].contains {
                remaining.range(of: $0, options: .caseInsensitive) != nil
                    && authored.range(of: $0, options: .caseInsensitive) == nil
            }
        }
    }

    public struct RestorationResult: Equatable, Sendable {
        public let text: String
        public let placeholderIntegrityWarning: Bool
        /// `text` still holds what is left of a placeholder. A placeholder that is only missing
        /// sets the warning alone, since a summary may drop it on purpose.
        public let containsDamagedPlaceholder: Bool

        public init(
            text: String,
            placeholderIntegrityWarning: Bool,
            containsDamagedPlaceholder: Bool = false
        ) {
            self.text = text
            self.placeholderIntegrityWarning = placeholderIntegrityWarning
            self.containsDamagedPlaceholder = containsDamagedPlaceholder
        }
    }

    public enum Evaluation: Equatable, Sendable {
        /// Request may be sent to a cloud backend using the scrubbed `RedactionContext`.
        case allowed(RedactionContext)
        /// Request must NOT be sent to a cloud backend; caller should fall back on-device
        /// or surface `AITransformError.egressBlocked(reason)`.
        case blocked(AIEgressBlockReason)
    }

    // MARK: - Compiled Regex Patterns

    private static let privateKeyRegex = try? NSRegularExpression(
        pattern: #"-----BEGIN\s+(?:[A-Z0-9]+\s+)?PRIVATE\s+KEY(?:\s+BLOCK)?-----"#,
        options: []
    )

    private static let knownSecretTokenRegex = try? NSRegularExpression(
        pattern: #"(?:sk-ant-[A-Za-z0-9_-]{16,}|sk-(?:proj-|live-|test-)?[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{22,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{35}|xox[baprs]-[0-9A-Za-z-]{10,}|eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,})"#,
        options: []
    )

    private static let emailRegex = try? NSRegularExpression(
        pattern: #"\b[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}\b"#,
        options: []
    )

    private static let govIDRegex = try? NSRegularExpression(
        pattern: #"\b(?!000|666|9\d{2})\d{3}-(?!00)\d{2}-(?!0000)\d{4}\b"#,
        options: []
    )

    private static let paymentCardRegex = try? NSRegularExpression(
        pattern: #"\b(?:\d[ -]?){13,19}\b"#,
        options: []
    )

    private static let phoneRegex = try? NSRegularExpression(
        pattern: #"(?<!\w)(?:\+\d{1,3}[\s.-]?)?(?:\(\d{3}\)|\d{3})[\s.-]\d{3}[\s.-]\d{4}(?!\w)"#,
        options: []
    )

    private static let uuidRegex = try? NSRegularExpression(
        pattern: #"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"#,
        options: []
    )

    /// Runs that read like words: `calculate`, `Buffer`, `HTTP`. Shorter runs do not count, because
    /// a random password is full of two-letter ones.
    private static let wordRunRegex = try? NSRegularExpression(
        pattern: #"[A-Z]?[a-z]{3,}|[A-Z]{4,}"#,
        options: []
    )

    /// Whitespace-free code and patterns: calls, subscripts, generics, character classes,
    /// regex escapes, ISO 8601 timestamps and semantic versions.
    private static let codeShapeRegex = try? NSRegularExpression(
        pattern: #"[A-Za-z_]\w*(?:\([^()]*\)|\[[^\[\]]*\])|[A-Za-z_]\w*<[A-Za-z0-9_,:.<>?\[\]]+>|\[[^\[\]]+\](?:[+*?]|\{\d)|\\[dwsbDWSB]|\d{4}-\d{2}-\d{2}T\d{2}:\d{2}|^v?\d+\.\d+\.\d+[-+]"#,
        options: []
    )

    /// Punctuation that password generators use and identifiers, paths, hashes and dates do not.
    private static let passwordPunctuation = Set("!@#$%^&*~".utf8)

    // MARK: - Evaluation

    /// Evaluates `input` and optional `customInstructions` before cloud dispatch.
    ///
    /// Order of checks:
    /// 1. Ephemeral Touch ID secret fingerprints in `ledger` -> `.blocked(.recentTouchIDSecret)`
    /// 2. Private key PEM/OpenSSH/PGP headers -> `.blocked(.privateKey)`
    /// 3. Known credential prefixes or high-entropy secret tokens -> `.blocked(.highEntropyCredential)`
    /// 4. Deterministic PII redaction (email, government ID, Luhn-valid payment card, phone)
    ///    -> `.allowed(RedactionContext)`
    public static func evaluate(
        input: String,
        customInstructions: String? = nil,
        ledger: RecentSecretFingerprintLedger = .shared
    ) -> Evaluation {
        let surfaces = [input, customInstructions].compactMap { $0 }

        for surface in surfaces where ledger.containsRecordedSecret(in: surface) {
            return .blocked(.recentTouchIDSecret)
        }

        for surface in surfaces where containsPrivateKeyHeader(in: surface) {
            return .blocked(.privateKey)
        }

        for surface in surfaces where containsHighEntropyCredential(in: surface) {
            return .blocked(.highEntropyCredential)
        }

        var state = RedactionState(authored: surfaces.joined(separator: "\n"))
        let redactedInput = redactPII(in: input, state: &state)
        let redactedInstructions = customInstructions.map { redactPII(in: $0, state: &state) }
        return .allowed(
            RedactionContext(
                redactedText: redactedInput,
                redactedCustomInstructions: redactedInstructions,
                redactedCount: state.placeholderToOriginal.count,
                placeholderToOriginal: state.placeholderToOriginal
            )
        )
    }

    // MARK: - Hard-Block Detectors

    public static func containsPrivateKeyHeader(in text: String) -> Bool {
        guard text.contains("-----BEGIN"), let regex = privateKeyRegex else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    public static func containsHighEntropyCredential(in text: String) -> Bool {
        guard text.utf8.count >= 16 else { return false }
        if let regex = knownSecretTokenRegex {
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            if regex.firstMatch(in: text, options: [], range: range) != nil {
                return true
            }
        }

        // Scan whitespace-delimited tokens for generic high-entropy secrets (API keys, bearer tokens).
        for rawToken in text.split(whereSeparator: { $0.isWhitespace || $0.isNewline }) {
            let raw = String(rawToken)
            let cleaned = stripWrappingPunctuation(raw)
            // The raw token too: a password may legitimately begin or end with wrapping punctuation.
            var candidates = [raw, cleaned]
            // Also inspect RHS of key=value or token:value assignments.
            if let sepIdx = cleaned.firstIndex(where: { $0 == "=" || $0 == ":" }) {
                let rhs = String(cleaned[cleaned.index(after: sepIdx)...])
                candidates.append(rhs)
                candidates.append(stripWrappingPunctuation(rhs))
            }

            for candidate in candidates where isHighEntropyToken(candidate) || isPunctuatedSecret(candidate) {
                return true
            }
        }
        return false
    }

    /// Passwords and secrets that carry punctuation outside the token alphabet that
    /// `isHighEntropyToken` accepts.
    private static func isPunctuatedSecret(_ token: String) -> Bool {
        let length = token.utf8.count
        guard length >= 20, length <= 512, !token.contains("://") else { return false }

        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var symbols = Set<UInt8>()
        var counts: [UInt8: Int] = [:]

        for byte in token.utf8 {
            switch byte {
            case 65...90:
                hasUpper = true
            case 97...122:
                hasLower = true
            case 48...57:
                hasDigit = true
            case 33...126:
                symbols.insert(byte)
            default:
                return false
            }
            counts[byte, default: 0] += 1
        }

        let classCount = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0) + (symbols.isEmpty ? 0 : 1)
        guard !symbols.isEmpty,
              classCount == 4 || (classCount == 3 && symbols.intersection(passwordPunctuation).count >= 2),
              shannonEntropy(counts: counts, total: length) >= 3.8 else {
            return false
        }

        let range = NSRange(token.startIndex..<token.endIndex, in: token)
        // Email addresses are redacted as PII rather than blocked.
        if let emailRegex, emailRegex.firstMatch(in: token, options: [], range: range)?.range == range {
            return false
        }
        if let codeShapeRegex, codeShapeRegex.firstMatch(in: token, options: [], range: range) != nil {
            return false
        }
        // Identifiers, paths and prose are mostly words; generated secrets are not.
        let wordLength = wordRunRegex?
            .matches(in: token, options: [], range: range)
            .reduce(0) { $0 + $1.range.length } ?? 0
        return wordLength * 5 < length * 2
    }

    private static func isHighEntropyToken(_ token: String) -> Bool {
        guard token.count >= 24, token.count <= 512 else { return false }
        // Exclude URLs, file paths, and standard UUIDs to avoid false positives.
        let lower = token.lowercased()
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") || lower.hasPrefix("file://") {
            return false
        }
        if token.contains("/") && token.filter({ $0 == "/" }).count >= 2 && !token.contains("+") {
            return false
        }
        if let uuidRegex {
            let range = NSRange(token.startIndex..<token.endIndex, in: token)
            if uuidRegex.firstMatch(in: token, options: [], range: range) != nil {
                return false
            }
        }

        var hasUpper = false
        var hasLower = false
        var hasDigit = false
        var hasAllowedSymbol = false
        var counts: [UInt8: Int] = [:]
        var total = 0

        for byte in token.utf8 {
            switch byte {
            case 65...90:
                hasUpper = true
            case 97...122:
                hasLower = true
            case 48...57:
                hasDigit = true
            case 43, 45, 47, 61, 95: // + - / = _
                hasAllowedSymbol = true
            default:
                // Non-token characters (spaces, prose punctuation, non-ASCII) disqualify generic token.
                return false
            }
            counts[byte, default: 0] += 1
            total += 1
        }

        let classCount = (hasUpper ? 1 : 0) + (hasLower ? 1 : 0) + (hasDigit ? 1 : 0) + (hasAllowedSymbol ? 1 : 0)
        // Require at least 3 character classes (or digits + letters with high entropy) to avoid
        // flagging camelCase identifiers or plain words.
        guard classCount >= 3 || (hasDigit && (hasUpper || hasLower) && token.count >= 32) else {
            return false
        }

        let entropy = shannonEntropy(counts: counts, total: total)
        return entropy >= 3.8
    }

    private static func shannonEntropy(counts: [UInt8: Int], total: Int) -> Double {
        guard total > 0 else { return 0 }
        let totalDouble = Double(total)
        var entropy = 0.0
        for count in counts.values where count > 0 {
            let probability = Double(count) / totalDouble
            entropy -= probability * log2(probability)
        }
        return entropy
    }

    private static func stripWrappingPunctuation(_ value: String) -> String {
        let trimSet = CharacterSet(charactersIn: "\"'`()[]{}<>,.;")
        return value.trimmingCharacters(in: trimSet)
    }

    // MARK: - Deterministic PII Redaction

    /// Sent with redacted text. An echo of it trips the damaged-placeholder check, so it cannot
    /// reach the document unnoticed.
    static let placeholderInstruction =
        "Tokens written as [[DT_…]] stand for private values. Keep every one exactly as written."

    static func containsPlaceholder(_ text: String) -> Bool {
        text.contains("[[DT_")
    }

    private struct RedactionState {
        /// Text the author wrote, whose own `[[DT_…]]` tokens must not be taken for placeholders.
        let authored: String
        var counters: [PIICategory: Int] = [:]
        var originalToPlaceholder: [String: String] = [:]
        var placeholderToOriginal: [String: String] = [:]

        mutating func placeholder(for original: String, category: PIICategory) -> String {
            let key = "\(category.rawValue)::\(original)"
            if let existing = originalToPlaceholder[key] {
                return existing
            }
            var nextIndex = (counters[category] ?? 0) + 1
            while authored.contains("[[DT_\(category.rawValue)_\(nextIndex)]]") { nextIndex += 1 }
            counters[category] = nextIndex
            let token = "[[DT_\(category.rawValue)_\(nextIndex)]]"
            originalToPlaceholder[key] = token
            placeholderToOriginal[token] = original
            return token
        }
    }

    private static func redactPII(in text: String, state: inout RedactionState) -> String {
        var current = text
        current = applyRegex(emailRegex, category: .email, in: current, state: &state)
        current = applyRegex(govIDRegex, category: .governmentID, in: current, state: &state)
        current = applyRegex(
            paymentCardRegex,
            category: .paymentCard,
            in: current,
            state: &state,
            validator: isValidPaymentCard
        )
        current = applyRegex(phoneRegex, category: .phone, in: current, state: &state)
        return current
    }

    private static func applyRegex(
        _ regex: NSRegularExpression?,
        category: PIICategory,
        in text: String,
        state: inout RedactionState,
        validator: ((String) -> Bool)? = nil
    ) -> String {
        guard let regex, !text.isEmpty else { return text }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: fullRange)
        guard !matches.isEmpty else { return text }

        var result = text
        // Assign placeholders left-to-right for deterministic numbering, then replace right-to-left.
        var replacements: [(Range<String.Index>, String)] = []
        replacements.reserveCapacity(matches.count)

        for match in matches {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let matched = String(text[swiftRange])
            if let validator, !validator(matched) {
                continue
            }
            let token = state.placeholder(for: matched, category: category)
            replacements.append((swiftRange, token))
        }

        for (swiftRange, token) in replacements.reversed() {
            result.replaceSubrange(swiftRange, with: token)
        }
        return result
    }

    /// Validates 13–19 digit payment card candidates with the Luhn checksum algorithm.
    public static func isValidPaymentCard(_ candidate: String) -> Bool {
        let digits = candidate.compactMap { ch -> Int? in
            guard let ascii = ch.asciiValue, ascii >= 48, ascii <= 57 else { return nil }
            return Int(ascii - 48)
        }
        guard digits.count >= 13, digits.count <= 19 else { return false }
        // Reject all-identical digits (e.g., 0000000000000000).
        if Set(digits).count == 1 { return false }

        var sum = 0
        let parity = digits.count % 2
        for (index, digit) in digits.enumerated() {
            if index % 2 == parity {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}
