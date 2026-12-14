import Foundation

/// Adapts single-braced competitor placeholders (`{cursor}`, `{clipboard}`) used by
/// Raycast and Alfred into DevType mustache macros (`{{cursor}}`, `{{clipboard}}`)
/// while detecting remaining unadapted dynamic placeholders without false-positiving
/// on ordinary code braces.
internal enum DynamicPlaceholderAdapter {

    struct Result: Equatable {
        let text: String
        let hasUnadaptedDynamicPlaceholder: Bool
        let didAdaptPlaceholder: Bool
    }

    /// Known dynamic placeholder prefixes used by Raycast and Alfred.
    private static let knownDynamicPrefixes: Set<String> = [
        "date", "time", "datetime", "isodate", "uuid",
        "clipboard", "cursor", "snippet", "argument",
        "selection", "random", "day", "month", "year",
        "hour", "minute", "second", "weekday"
    ]

    static func adapt(_ input: String) -> Result {
        guard input.contains("{") else {
            return Result(text: input, hasUnadaptedDynamicPlaceholder: false, didAdaptPlaceholder: false)
        }

        let chars = Array(input)
        var output = ""
        output.reserveCapacity(input.count)
        var hasUnadapted = false
        var didAdapt = false
        var index = 0

        while index < chars.count {
            if chars[index] == "{" {
                // Skip already double-braced `{{...}}` tokens verbatim.
                if index + 1 < chars.count && chars[index + 1] == "{" {
                    output.append("{")
                    output.append("{")
                    index += 2
                    continue
                }

                // Look for a matching closing `}` on the same line without nested braces.
                var end = index + 1
                var foundClose = false
                while end < chars.count {
                    let c = chars[end]
                    if c == "}" {
                        foundClose = true
                        break
                    }
                    if c == "{" || c == "\n" || c == "\r" {
                        break
                    }
                    end += 1
                }

                if foundClose && end > index + 1 {
                    let isDoubleClose = (end + 1 < chars.count && chars[end + 1] == "}")
                    if !isDoubleClose {
                        let inner = String(chars[(index + 1)..<end])
                        let normalized = inner.trimmingCharacters(in: .whitespaces).lowercased()
                        if normalized == "cursor" {
                            output.append("{{cursor}}")
                            didAdapt = true
                            index = end + 1
                            continue
                        }
                        if normalized == "clipboard" {
                            output.append("{{clipboard}}")
                            didAdapt = true
                            index = end + 1
                            continue
                        }
                        if isKnownDynamicPlaceholder(normalized) {
                            hasUnadapted = true
                        }
                    }
                }
            }

            output.append(chars[index])
            index += 1
        }

        return Result(
            text: output,
            hasUnadaptedDynamicPlaceholder: hasUnadapted,
            didAdaptPlaceholder: didAdapt
        )
    }

    private static func isKnownDynamicPlaceholder(_ normalizedInner: String) -> Bool {
        guard !normalizedInner.isEmpty else { return false }
        // Extract the leading ASCII word before whitespace, `:`, `+`, `-`, `=`, or `,`.
        var keyword = ""
        for scalar in normalizedInner.unicodeScalars {
            if (scalar.value >= 97 && scalar.value <= 122) {
                keyword.unicodeScalars.append(scalar)
            } else {
                break
            }
        }
        guard !keyword.isEmpty, knownDynamicPrefixes.contains(keyword) else {
            return false
        }
        // Ensure the character immediately after the keyword (if any) is a placeholder delimiter,
        // not part of an unrelated identifier.
        if keyword.count == normalizedInner.count {
            return true
        }
        let nextIndex = normalizedInner.index(normalizedInner.startIndex, offsetBy: keyword.count)
        let delimiter = normalizedInner[nextIndex]
        return delimiter == " " || delimiter == ":" || delimiter == "+" || delimiter == "-" || delimiter == "="
    }
}
