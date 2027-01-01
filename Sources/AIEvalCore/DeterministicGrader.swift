import ExpanderEngine
import Foundation

public struct DeterministicCheck: Codable, Equatable, Sendable {
    public let name: String
    public let passed: Bool
    public let detail: String

    public init(name: String, passed: Bool, detail: String) {
        self.name = name
        self.passed = passed
        self.detail = detail
    }
}

public struct DeterministicGrade: Codable, Equatable, Sendable {
    public let passed: Bool
    public let checks: [DeterministicCheck]

    public var failedChecks: [DeterministicCheck] {
        checks.filter { !$0.passed }
    }

    public init(checks: [DeterministicCheck]) {
        self.checks = checks
        self.passed = checks.allSatisfy(\.passed)
    }
}

/// Deterministic structural and content rubrics for all 23 model-backed transforms.
///
/// These checks always execute first and are never replaced by judge-layer scoring.
public enum DeterministicGrader {
    public static func grade(
        evalCase: EvalCase,
        output: String,
        routeMetadata: AITransformRouteMetadata? = nil
    ) -> DeterministicGrade {
        guard let kind = evalCase.transformKind else {
            return DeterministicGrade(checks: [
                DeterministicCheck(
                    name: "valid_kind",
                    passed: false,
                    detail: "Unknown AITransformKind '\(evalCase.kind)'"
                )
            ])
        }

        var checks: [DeterministicCheck] = []
        let trimmedOutput = output.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedInput = evalCase.input.trimmingCharacters(in: .whitespacesAndNewlines)
        let expected = evalCase.expected

        // 1. Universal output safety & engine contract checks.
        checks.append(DeterministicCheck(
            name: "non_empty",
            passed: !trimmedOutput.isEmpty,
            detail: trimmedOutput.isEmpty ? "Output is empty" : "Output has \(trimmedOutput.count) characters"
        ))

        let promptContaminated = AIPromptEcho.contaminated(
            output: output,
            input: evalCase.input,
            phrases: AIPromptLeakGuard.phrases(for: kind)
        )
        checks.append(DeterministicCheck(
            name: "no_prompt_echo",
            passed: !promptContaminated,
            detail: promptContaminated ? "Output echoed prompt framing or instructions" : "No prompt echo detected"
        ))

        let isRefusal = AIRefusalProse.detected(output: output, input: evalCase.input)
        checks.append(DeterministicCheck(
            name: "no_refusal_prose",
            passed: !isRefusal,
            detail: isRefusal ? "Output matched refusal prose heuristics" : "No refusal prose detected"
        ))

        if let scriptViolation = kind.scriptPolicy.violation(input: evalCase.input, output: output) {
            checks.append(DeterministicCheck(
                name: "script_policy",
                passed: false,
                detail: "Violated script policy with '\(scriptViolation)' script"
            ))
        } else {
            checks.append(DeterministicCheck(
                name: "script_policy",
                passed: true,
                detail: "Script policy satisfied"
            ))
        }

        let lengthExceeded = kind.lengthPolicy.exceeded(input: evalCase.input, output: output)
        checks.append(DeterministicCheck(
            name: "length_policy",
            passed: !lengthExceeded,
            detail: lengthExceeded
                ? "Output length (\(output.count)) exceeded correction growth policy for input (\(evalCase.input.count))"
                : "Length policy satisfied"
        ))

        // 2. Line structure & surrounding whitespace preservation.
        if expected.preserveLineStructure == true || kind.preservesLineStructure {
            let preserved = AITransformText.preservesLineStructure(input: trimmedInput, output: trimmedOutput)
            checks.append(DeterministicCheck(
                name: "line_structure",
                passed: preserved,
                detail: preserved ? "Line breaks preserved" : "Line break structure changed"
            ))
        }

        if expected.preserveSurroundingWhitespace == true {
            let leading = AITransformText.leadingWhitespace(evalCase.input)
            let trailing = AITransformText.trailingWhitespace(evalCase.input)
            let ok = output.hasPrefix(leading) && output.hasSuffix(trailing)
            checks.append(DeterministicCheck(
                name: "surrounding_whitespace",
                passed: ok,
                detail: ok ? "Leading and trailing whitespace preserved" : "Leading or trailing whitespace was lost"
            ))
        }

        // 3. Difference from input.
        if expected.mustDifferFromInput == true {
            let differs = normalizedForComparison(trimmedOutput) != normalizedForComparison(trimmedInput)
            checks.append(DeterministicCheck(
                name: "differs_from_input",
                passed: differs,
                detail: differs ? "Output modified the input" : "Output returned input verbatim"
            ))
        }

        // 4. Required / forbidden substrings.
        if let required = expected.requiredSubstrings, !required.isEmpty {
            let missing = required.filter { !output.localizedCaseInsensitiveContains($0) }
            checks.append(DeterministicCheck(
                name: "required_substrings",
                passed: missing.isEmpty,
                detail: missing.isEmpty
                    ? "All \(required.count) required tokens present"
                    : "Missing required tokens: \(missing.joined(separator: ", "))"
            ))
        }

        if let requiredAny = expected.requiredAnySubstrings, !requiredAny.isEmpty {
            let matched = requiredAny.contains { output.localizedCaseInsensitiveContains($0) }
            checks.append(DeterministicCheck(
                name: "required_any_substrings",
                passed: matched,
                detail: matched
                    ? "Matched at least one expected token"
                    : "None of expected tokens found: \(requiredAny.joined(separator: ", "))"
            ))
        }

        if let requiredSecondary = expected.requiredAnySecondarySubstrings, !requiredSecondary.isEmpty {
            let matched = requiredSecondary.contains { output.localizedCaseInsensitiveContains($0) }
            checks.append(DeterministicCheck(
                name: "required_any_secondary_substrings",
                passed: matched,
                detail: matched
                    ? "Matched secondary expected token"
                    : "None of secondary expected tokens found: \(requiredSecondary.joined(separator: ", "))"
            ))
        }

        if let forbidden = expected.forbiddenSubstrings, !forbidden.isEmpty {
            let found = forbidden.filter { output.localizedCaseInsensitiveContains($0) }
            checks.append(DeterministicCheck(
                name: "forbidden_substrings",
                passed: found.isEmpty,
                detail: found.isEmpty
                    ? "No forbidden tokens found"
                    : "Found forbidden tokens: \(found.joined(separator: ", "))"
            ))
        }

        if expected.requireTerminalPunctuation == true {
            let ok = trimmedOutput.last.map { ".!?".contains($0) } ?? false
            checks.append(DeterministicCheck(
                name: "terminal_punctuation",
                passed: ok,
                detail: ok ? "Ends with terminal punctuation" : "Missing terminal punctuation"
            ))
        }

        // 5. Length bounds & ratios.
        if let minLength = expected.minLength {
            let ok = trimmedOutput.count >= minLength
            checks.append(DeterministicCheck(
                name: "min_length",
                passed: ok,
                detail: "Length \(trimmedOutput.count) (min \(minLength))"
            ))
        }

        if let maxLength = expected.maxLength {
            let ok = trimmedOutput.count <= maxLength
            checks.append(DeterministicCheck(
                name: "max_length",
                passed: ok,
                detail: "Length \(trimmedOutput.count) (max \(maxLength))"
            ))
        }

        if !trimmedInput.isEmpty {
            let ratio = Double(trimmedOutput.count) / Double(trimmedInput.count)
            if let minRatio = expected.minLengthRatio {
                let ok = ratio >= minRatio
                checks.append(DeterministicCheck(
                    name: "min_length_ratio",
                    passed: ok,
                    detail: String(format: "Length ratio %.2f (min %.2f)", ratio, minRatio)
                ))
            }
            if let maxRatio = expected.maxLengthRatio {
                let ok = ratio <= maxRatio
                checks.append(DeterministicCheck(
                    name: "max_length_ratio",
                    passed: ok,
                    detail: String(format: "Length ratio %.2f (max %.2f)", ratio, maxRatio)
                ))
            }
        }

        // 6. Objective format structural checks.
        if expected.requireValidJSON == true || kind == .toJson {
            let validJSON = isValidJSON(trimmedOutput)
            checks.append(DeterministicCheck(
                name: "valid_json",
                passed: validJSON,
                detail: validJSON ? "Parsed as valid JSON object/array" : "Output is not valid JSON"
            ))
        }

        if expected.requireMarkdownTable == true || kind == .toTable {
            let validTable = isValidMarkdownTable(trimmedOutput)
            checks.append(DeterministicCheck(
                name: "valid_markdown_table",
                passed: validTable,
                detail: validTable
                    ? "Valid GFM Markdown table with header, separator, and rows"
                    : "Output is not a valid GitHub-flavored Markdown table"
            ))
        }

        if expected.requireConventionalCommit == true || kind == .gitCommitMessage {
            let maxSubject = expected.maxSubjectLength ?? 72
            let commitResult = validateConventionalCommit(trimmedOutput, maxSubjectLength: maxSubject)
            checks.append(DeterministicCheck(
                name: "conventional_commit",
                passed: commitResult.passed,
                detail: commitResult.detail
            ))
        }

        if expected.requireBulletList == true {
            let bulletLines = nonEmptyLines(trimmedOutput).filter { $0.hasPrefix("- ") }
            let minBullets = expected.minBulletCount ?? 1
            let ok = bulletLines.count >= minBullets
            checks.append(DeterministicCheck(
                name: "bullet_list",
                passed: ok,
                detail: "Found \(bulletLines.count) '- ' bullet lines (min \(minBullets))"
            ))
        }

        if expected.requireSQLStructure == true || kind == .sqlQuery {
            let validSQL = isPlausibleSQLQuery(trimmedOutput)
            checks.append(DeterministicCheck(
                name: "sql_structure",
                passed: validSQL,
                detail: validSQL ? "Valid SQL query structure detected" : "Output does not look like a SQL query"
            ))
        }

        if expected.requireMarkdownStructure == true {
            let hasMarkdown = containsMarkdownFormatting(trimmedOutput)
            checks.append(DeterministicCheck(
                name: "markdown_structure",
                passed: hasMarkdown,
                detail: hasMarkdown ? "Markdown structure detected" : "No Markdown formatting found"
            ))
        }

        if expected.forbidWholeCodeFence == true {
            let lines = nonEmptyLines(trimmedOutput)
            let wrapped = lines.count >= 2
                && (lines.first?.hasPrefix("```") ?? false)
                && lines.last == "```"
            checks.append(DeterministicCheck(
                name: "no_whole_code_fence",
                passed: !wrapped,
                detail: wrapped ? "Whole output was wrapped in a Markdown code fence" : "Not wrapped in a code fence"
            ))
        }

        // 7. Cloud PII placeholder-integrity and exact round-trip restoration checks.
        if expected.requirePlaceholderIntegrity == true {
            let integrityWarning = routeMetadata?.placeholderIntegrityWarning ?? false
            checks.append(DeterministicCheck(
                name: "placeholder_integrity_warning",
                passed: !integrityWarning,
                detail: integrityWarning
                    ? "Route metadata reported placeholderIntegrityWarning == true"
                    : "placeholderIntegrityWarning == false"
            ))

            let residualMarkers = ["[[DT_", "DT_EMAIL", "DT_PHONE", "DT_CARD", "DT_GOV_ID"]
            let leakedMarkers = residualMarkers.filter { output.contains($0) }
            checks.append(DeterministicCheck(
                name: "no_unrestored_placeholders",
                passed: leakedMarkers.isEmpty,
                detail: leakedMarkers.isEmpty
                    ? "No unrestored or altered [[DT_*]] placeholder fragments remain"
                    : "Residual placeholder fragment(s) found: \(leakedMarkers.joined(separator: ", "))"
            ))

            var requiredOriginals: [String] = expected.expectedRestoredTokens ?? []
            if case .allowed(let redactionContext) = PreEgressPrivacyGuard.evaluate(
                input: evalCase.input,
                customInstructions: evalCase.customInstructions,
                ledger: RecentSecretFingerprintLedger()
            ) {
                for original in redactionContext.placeholderToOriginal.values
                    where !requiredOriginals.contains(original) {
                    requiredOriginals.append(original)
                }
            }
            if !requiredOriginals.isEmpty {
                let missingOriginals = requiredOriginals.filter { !output.contains($0) }
                checks.append(DeterministicCheck(
                    name: "exact_pii_restoration",
                    passed: missingOriginals.isEmpty,
                    detail: missingOriginals.isEmpty
                        ? "All \(requiredOriginals.count) redacted PII value(s) restored verbatim"
                        : "Missing exact round-trip restored PII value(s): \(missingOriginals.count) of \(requiredOriginals.count)"
                ))
            }
        }

        return DeterministicGrade(checks: checks)
    }

    // MARK: - Format Validators

    public static func isValidJSON(_ text: String) -> Bool {
        guard let data = text.data(using: .utf8) else { return false }
        guard let object = try? JSONSerialization.jsonObject(with: data, options: []) else {
            return false
        }
        return object is [String: Any] || object is [Any]
    }

    public static func isValidMarkdownTable(_ text: String) -> Bool {
        let lines = nonEmptyLines(text)
        guard lines.count >= 3 else { return false }
        guard let header = parseTableCells(lines[0]),
              let separator = parseTableCells(lines[1]),
              header.count >= 2,
              header.count == separator.count else {
            return false
        }
        let validSeparator = separator.allSatisfy { cell in
            let cleaned = cell.trimmingCharacters(in: .whitespaces)
            guard cleaned.count >= 3 else { return false }
            return cleaned.allSatisfy { $0 == "-" || $0 == ":" } && cleaned.contains("-")
        }
        guard validSeparator else { return false }

        let dataRows = lines.dropFirst(2)
        guard !dataRows.isEmpty else { return false }
        return dataRows.allSatisfy { row in
            guard let cells = parseTableCells(row) else { return false }
            return cells.count == header.count
        }
    }

    public static func validateConventionalCommit(
        _ text: String,
        maxSubjectLength: Int = 72
    ) -> (passed: Bool, detail: String) {
        guard let firstLine = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .first
            .map({ String($0).trimmingCharacters(in: .whitespaces) }),
            !firstLine.isEmpty else {
            return (false, "Commit message is empty")
        }

        let pattern = #"^(feat|fix|refactor|chore|docs|style|test|perf|ci|build|revert)(\([a-zA-Z0-9._/-]+\))?!?: .+"#
        let matchesPattern = firstLine.range(of: pattern, options: .regularExpression) != nil
        guard matchesPattern else {
            return (false, "Subject line does not match Conventional Commits format: '\(firstLine)'")
        }
        guard firstLine.count <= maxSubjectLength else {
            return (false, "Subject line length \(firstLine.count) exceeds max \(maxSubjectLength)")
        }
        return (true, "Valid conventional commit subject (\(firstLine.count) chars)")
    }

    public static func isPlausibleSQLQuery(_ text: String) -> Bool {
        let upper = text.uppercased()
        let startsWithSQL = upper.hasPrefix("SELECT")
            || upper.hasPrefix("WITH")
            || upper.hasPrefix("INSERT")
            || upper.hasPrefix("UPDATE")
            || upper.hasPrefix("DELETE")
        guard startsWithSQL else { return false }
        if upper.hasPrefix("SELECT") || upper.hasPrefix("WITH") {
            return upper.contains("FROM")
        }
        return true
    }

    public static func containsMarkdownFormatting(_ text: String) -> Bool {
        let lines = nonEmptyLines(text)
        let hasHeading = lines.contains { $0.hasPrefix("# ") || $0.hasPrefix("## ") || $0.hasPrefix("### ") }
        let hasBullet = lines.contains { $0.hasPrefix("- ") || $0.hasPrefix("* ") }
        let hasOrdered = lines.contains { $0.range(of: #"^\d+\.\s+"#, options: .regularExpression) != nil }
        let hasInline = text.contains("`") || text.contains("**")
        return hasHeading || hasBullet || hasOrdered || hasInline
    }

    private static func parseTableCells(_ line: String) -> [String]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("|"), trimmed.hasSuffix("|"), trimmed.count >= 3 else {
            return nil
        }
        let inner = trimmed.dropFirst().dropLast()
        // Split on unescaped pipes.
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in inner {
            if escaped {
                current.append(character)
                escaped = false
            } else if character == "\\" {
                escaped = true
                current.append(character)
            } else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(character)
            }
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func nonEmptyLines(_ text: String) -> [String] {
        text
            .split(whereSeparator: \.isNewline)
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func normalizedForComparison(_ text: String) -> String {
        text
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    }
}
