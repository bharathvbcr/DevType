import Foundation

/// Pure-Foundation Markdown-to-speech renderer with linear scan budgets.
///
/// Strips headings, emphasis, strikethrough, inline code, code fences, link URLs,
/// blockquotes, tables, thematic breaks, and list bullet prefixes (`- `, `* `, `+ `, `• `),
/// joining non-empty block boundaries with newlines so TTS voices insert natural pauses.
/// Inputs consisting solely of formatting rules (such as `---`) render to `""`.
public struct SpeechMarkdownRenderer: Sendable {
    /// Hard input cap so oversized documents cannot stall the rendering path.
    static let maximumInputBytes = 512_000
    /// Linear scan budget per character for delimiter matching.
    static let scanBudgetPerCharacter = 24
    static let scanBudgetFloor = 50_000
    /// Maximum recursion depth for nested inline formatting (e.g. `[**bold**](url)`).
    static let maximumInlineDepth = 4

    public init() {}

    /// Renders Markdown `text` into clean, pause-delimited spoken prose.
    public func render(_ text: String) -> String {
        guard !text.isEmpty else { return "" }
        guard text.utf8.count <= Self.maximumInputBytes else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let source = Self.splitLines(text)
        let tableRows = Self.tableRowIndices(source)

        var budget = max(Self.scanBudgetFloor, text.count * Self.scanBudgetPerCharacter)
        var blocks: [String] = []
        blocks.reserveCapacity(source.count)

        var fenceMarker: Character?
        var fenceLength = 0

        for (index, rawLine) in source.enumerated() {
            if let marker = fenceMarker {
                if Self.closesFence(rawLine, marker: marker, length: fenceLength) {
                    fenceMarker = nil
                    fenceLength = 0
                    continue
                }
                let trimmed = rawLine.trimmingCharacters(in: .whitespaces)
                if !trimmed.isEmpty {
                    blocks.append(trimmed)
                }
                continue
            }

            var body = rawLine
            var dropped = false
            var rounds = 0
            let maximumRounds = max(8, rawLine.count)
            let isTableRow = tableRows.contains(index)

            while rounds < maximumRounds {
                rounds += 1
                let before = body

                if let open = Self.opensFence(body) {
                    fenceMarker = open.marker
                    fenceLength = open.length
                    dropped = true
                    break
                }
                if Self.isThematicBreakOrSetextRule(body, previous: blocks.last) {
                    dropped = true
                    break
                }
                if Self.isSetextUnderline(body, previous: blocks.last) {
                    dropped = true
                    break
                }
                if Self.isTableDelimiterRow(body) {
                    dropped = true
                    break
                }
                if Self.isReferenceDefinition(body) {
                    dropped = true
                    break
                }

                if isTableRow {
                    break
                }

                body = Self.strippingBlockPrefixes(body)
                if body == before { break }
            }

            if dropped {
                continue
            }

            if isTableRow {
                body = Self.renderTableRow(body, budget: &budget)
            } else {
                body = Self.strippingInline(body, depth: 0, budget: &budget)
            }

            let cleaned = body.trimmingCharacters(in: .whitespaces)
            if !cleaned.isEmpty {
                blocks.append(cleaned)
            }
        }

        return blocks.joined(separator: "\n")
    }

    // MARK: - Line Splitting

    private static func splitLines(_ text: String) -> [String] {
        var result: [String] = []
        var current = ""
        for character in text {
            if character.isNewline {
                result.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        result.append(current)
        return result
    }

    // MARK: - Fences

    private static func opensFence(_ line: String) -> (marker: Character, length: Int)? {
        let trimmed = line.drop(while: { $0 == " " })
        guard line.count - trimmed.count <= 3 else { return nil }
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }

        let run = trimmed.prefix(while: { $0 == first }).count
        guard run >= 3 else { return nil }

        let info = trimmed.dropFirst(run)
        if first == "`", info.contains("`") { return nil }
        return (first, run)
    }

    private static func closesFence(_ line: String, marker: Character, length: Int) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0 == marker }) else { return false }
        return trimmed.count >= length
    }

    // MARK: - Rules, Underlines, and Reference Definitions

    private static func isThematicBreakOrSetextRule(_ line: String, previous: String?) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "-" || first == "*" || first == "_" else { return false }
        let markers = trimmed.filter { !$0.isWhitespace }
        guard markers.allSatisfy({ $0 == first }) else { return false }
        if markers.count >= 3 { return true }
        return first == "-" && markers.count == 2 && !(previous ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isSetextUnderline(_ line: String, previous: String?) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.allSatisfy({ $0 == "=" }) else { return false }
        return !(previous ?? "").trimmingCharacters(in: .whitespaces).isEmpty
    }

    private static func isReferenceDefinition(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") else { return false }
        let afterLabel = trimmed[trimmed.index(after: close)...]
        guard afterLabel.hasPrefix(":") else { return false }
        let value = afterLabel.dropFirst().trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, !value.contains(" ") else { return false }
        return value.contains("://") || value.hasPrefix("<") || value.hasPrefix("/")
            || value.hasPrefix("#") || value.hasPrefix("www.") || value.hasPrefix("mailto:")
    }

    // MARK: - Tables

    private static func tableRowIndices(_ contents: [String]) -> Set<Int> {
        var rows: Set<Int> = []
        var blockStart = 0
        var index = 0

        func closeBlock(end: Int) {
            guard end > blockStart else { return }
            let range = blockStart..<end
            if range.contains(where: { isTableDelimiterRow(contents[$0]) }) {
                rows.formUnion(range)
            }
        }

        while index < contents.count {
            if contents[index].contains("|") && !contents[index].trimmingCharacters(in: .whitespaces).isEmpty {
                index += 1
            } else {
                closeBlock(end: index)
                index += 1
                blockStart = index
            }
        }
        closeBlock(end: contents.count)
        return rows
    }

    private static func isTableDelimiterRow(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        return trimmed.allSatisfy { $0 == "|" || $0 == "-" || $0 == ":" || $0 == " " }
    }

    private static func renderTableRow(_ line: String, budget: inout Int) -> String {
        var core = Substring(line.trimmingCharacters(in: .whitespaces))
        if core.hasPrefix("|") { core = core.dropFirst() }
        if core.hasSuffix("|") { core = core.dropLast() }
        let rawCells = core.split(separator: "|", omittingEmptySubsequences: false)
        var spokenCells: [String] = []
        spokenCells.reserveCapacity(rawCells.count)
        for cell in rawCells {
            let stripped = strippingInline(
                String(cell).trimmingCharacters(in: .whitespaces),
                depth: 0,
                budget: &budget
            ).trimmingCharacters(in: .whitespaces)
            if !stripped.isEmpty {
                spokenCells.append(stripped)
            }
        }
        return spokenCells.joined(separator: ", ")
    }

    // MARK: - Block Prefixes

    private static func strippingBlockPrefixes(_ line: String) -> String {
        var rest = Substring(line)

        func dropLeadingSpaces() {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
        }

        dropLeadingSpaces()

        for _ in 0..<max(1, line.count) {
            let before = rest

            // Stacked blockquotes (`> `, `> > `)
            var scan = rest
            var unwrappedQuote = false
            while true {
                let afterSpaces = scan.drop(while: { $0 == " " || $0 == "\t" })
                guard afterSpaces.hasPrefix(">") else { break }
                scan = afterSpaces.dropFirst()
                if scan.hasPrefix(" ") || scan.hasPrefix("\t") {
                    scan = scan.dropFirst()
                }
                unwrappedQuote = true
            }
            if unwrappedQuote {
                rest = scan
                dropLeadingSpaces()
            }

            // ATX headings (`# Heading`, `## Heading ##`)
            if rest.hasPrefix("#") {
                let hashes = rest.prefix(while: { $0 == "#" }).count
                let after = rest.dropFirst(hashes)
                if hashes <= 6, after.isEmpty || after.first == " " || after.first == "\t" {
                    rest = after.drop(while: { $0 == " " || $0 == "\t" })
                    let tail = rest.reversed().prefix(while: { $0 == "#" }).count
                    if tail > 0 {
                        let withoutTail = rest.dropLast(tail)
                        if withoutTail.isEmpty || withoutTail.hasSuffix(" ") {
                            rest = withoutTail
                            while rest.hasSuffix(" ") { rest = rest.dropLast() }
                        }
                    }
                }
            }

            // Unordered list bullet prefixes (`- `, `* `, `+ `, `• `) and optional task checkboxes
            if let marker = rest.first, marker == "-" || marker == "*" || marker == "+" || marker == "•" {
                let after = rest.dropFirst()
                if after.first == " " || after.first == "\t" {
                    rest = after.drop(while: { $0 == " " || $0 == "\t" })
                    rest = stripTaskCheckboxPrefix(rest)
                }
            }

            if rest == before { break }
        }

        return String(rest)
    }

    private static func stripTaskCheckboxPrefix(_ rest: Substring) -> Substring {
        guard rest.hasPrefix("[") else { return rest }
        let afterOpen = rest.dropFirst()
        guard let stateChar = afterOpen.first,
              stateChar == " " || stateChar == "x" || stateChar == "X" else {
            return rest
        }
        let afterState = afterOpen.dropFirst()
        guard afterState.hasPrefix("]") else { return rest }
        let afterClose = afterState.dropFirst()
        guard afterClose.isEmpty || afterClose.first == " " || afterClose.first == "\t" else {
            return rest
        }
        return afterClose.drop(while: { $0 == " " || $0 == "\t" })
    }

    // MARK: - Inline Constructs

    private static func strippingInline(
        _ line: String,
        depth: Int,
        budget: inout Int
    ) -> String {
        guard depth <= maximumInlineDepth else { return line }
        guard line.contains(where: { "`*_~[]<!\\".contains($0) }) else { return line }

        let chars = Array(line)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        var index = 0

        while index < chars.count {
            guard budget > 0 else {
                out.append(contentsOf: chars[index...])
                break
            }
            budget -= 1
            let character = chars[index]

            if character == "\\", index + 1 < chars.count, isMarkdownPunctuation(chars[index + 1]) {
                out.append(chars[index + 1])
                index += 2
                continue
            }

            if character == "`" {
                let run = runLength(chars, from: index, of: "`")
                if let close = indexOfRun(chars, from: index + run, of: "`", length: run, budget: &budget) {
                    var inner = Array(chars[(index + run)..<close])
                    if inner.count >= 2, inner.first == " ", inner.last == " " {
                        inner = Array(inner.dropFirst().dropLast())
                    }
                    out.append(contentsOf: inner)
                    index = close + run
                    continue
                }
                out.append(contentsOf: chars[index..<(index + run)])
                index += run
                continue
            }

            if character == "!", index + 1 < chars.count, chars[index + 1] == "[",
               let link = parseLink(chars, bracketAt: index + 1, budget: &budget) {
                out.append(contentsOf: Array(strippingInline(
                    String(chars[link.textRange]), depth: depth + 1, budget: &budget
                )))
                index = link.end
                continue
            }

            if character == "[", let link = parseLink(chars, bracketAt: index, budget: &budget) {
                out.append(contentsOf: Array(strippingInline(
                    String(chars[link.textRange]), depth: depth + 1, budget: &budget
                )))
                index = link.end
                continue
            }

            if character == "<", let autolink = parseAutolink(chars, from: index) {
                out.append(contentsOf: chars[autolink.urlRange])
                index = autolink.end
                continue
            }

            if character == "*" || character == "_" || character == "~" {
                if let span = parseDelimited(
                    chars,
                    from: index,
                    marker: character,
                    minimumRun: character == "~" ? 2 : 1,
                    budget: &budget
                ) {
                    out.append(contentsOf: Array(strippingInline(
                        String(chars[span.contentRange]), depth: depth + 1, budget: &budget
                    )))
                    index = span.end
                    continue
                }
            }

            out.append(character)
            index += 1
        }

        return String(out)
    }

    private static func isMarkdownPunctuation(_ character: Character) -> Bool {
        "\\`*_{}[]()#+-.!|~<>".contains(character)
    }

    private static func runLength(_ chars: [Character], from index: Int, of marker: Character) -> Int {
        var length = 0
        var cursor = index
        while cursor < chars.count, chars[cursor] == marker {
            length += 1
            cursor += 1
        }
        return length
    }

    private static func indexOfRun(
        _ chars: [Character],
        from start: Int,
        of marker: Character,
        length: Int,
        budget: inout Int
    ) -> Int? {
        var cursor = start
        while cursor < chars.count {
            guard budget > 0 else { return nil }
            budget -= 1
            if chars[cursor] == marker {
                let run = runLength(chars, from: cursor, of: marker)
                if run == length { return cursor }
                cursor += run
            } else {
                cursor += 1
            }
        }
        return nil
    }

    // MARK: - Links

    private struct ParsedLink {
        let textRange: Range<Int>
        let end: Int
    }

    private static func parseLink(
        _ chars: [Character],
        bracketAt open: Int,
        budget: inout Int
    ) -> ParsedLink? {
        guard let close = matchingBracket(chars, from: open, open: "[", close: "]", budget: &budget) else {
            return nil
        }
        let text = (open + 1)..<close
        let next = close + 1
        guard next < chars.count else { return nil }

        if chars[next] == "(" {
            guard let end = matchingBracket(chars, from: next, open: "(", close: ")", budget: &budget) else {
                return nil
            }
            return ParsedLink(textRange: text, end: end + 1)
        }
        if chars[next] == "[" {
            guard let end = matchingBracket(chars, from: next, open: "[", close: "]", budget: &budget) else {
                return nil
            }
            return ParsedLink(textRange: text, end: end + 1)
        }
        return nil
    }

    private static func matchingBracket(
        _ chars: [Character],
        from open: Int,
        open openCharacter: Character,
        close closeCharacter: Character,
        budget: inout Int
    ) -> Int? {
        var depth = 0
        var cursor = open
        while cursor < chars.count {
            guard budget > 0 else { return nil }
            budget -= 1
            let character = chars[cursor]
            if character == "\\", cursor + 1 < chars.count {
                cursor += 2
                continue
            }
            if character == openCharacter {
                depth += 1
            } else if character == closeCharacter {
                depth -= 1
                if depth == 0 { return cursor }
            }
            cursor += 1
        }
        return nil
    }

    private struct ParsedAutolink {
        let urlRange: Range<Int>
        let end: Int
    }

    private static func parseAutolink(_ chars: [Character], from open: Int) -> ParsedAutolink? {
        var cursor = open + 1
        while cursor < chars.count, chars[cursor] != ">" {
            if chars[cursor].isWhitespace || chars[cursor] == "<" { return nil }
            cursor += 1
        }
        guard cursor < chars.count, cursor > open + 1 else { return nil }
        let url = String(chars[(open + 1)..<cursor])
        guard url.contains("://") || url.hasPrefix("mailto:") || url.hasPrefix("www.") else { return nil }
        return ParsedAutolink(urlRange: (open + 1)..<cursor, end: cursor + 1)
    }

    // MARK: - Emphasis

    private struct ParsedSpan {
        let contentRange: Range<Int>
        let end: Int
    }

    private static func parseDelimited(
        _ chars: [Character],
        from open: Int,
        marker: Character,
        minimumRun: Int,
        budget: inout Int
    ) -> ParsedSpan? {
        let run = min(runLength(chars, from: open, of: marker), 3)
        guard run >= minimumRun else { return nil }
        if marker == "~", run != 2 { return nil }

        guard canOpen(after: open > 0 ? chars[open - 1] : nil) else { return nil }
        let contentStart = open + run
        guard contentStart < chars.count, !chars[contentStart].isWhitespace else { return nil }

        var cursor = contentStart
        while cursor < chars.count {
            guard budget > 0 else { return nil }
            budget -= 1
            guard chars[cursor] == marker else {
                cursor += 1
                continue
            }
            let closeRun = runLength(chars, from: cursor, of: marker)
            guard closeRun >= run else {
                cursor += closeRun
                continue
            }
            guard !chars[cursor - 1].isWhitespace else {
                cursor += closeRun
                continue
            }
            let after = cursor + run
            guard canClose(before: after < chars.count ? chars[after] : nil) else {
                cursor += closeRun
                continue
            }
            let content = contentStart..<cursor
            if marker == "_", run >= 2, chars[content].allSatisfy({ isWordCharacter($0) }) {
                return nil
            }
            return ParsedSpan(contentRange: content, end: after)
        }
        return nil
    }

    private static func isWordCharacter(_ character: Character) -> Bool {
        character.isASCII && (character.isLetter || character.isNumber || character == "_")
    }

    private static func canOpen(after character: Character?) -> Bool {
        guard let character else { return true }
        if character.isWhitespace { return true }
        if character == "_" { return false }
        if character.isPunctuation || character == "<" { return true }
        return isCJKCharacter(character)
    }

    private static func canClose(before character: Character?) -> Bool {
        guard let character else { return true }
        if character.isWhitespace { return true }
        if character == "_" { return false }
        if character.isPunctuation || character == ">" { return true }
        return isCJKCharacter(character)
    }

    private static func isCJKCharacter(_ character: Character) -> Bool {
        character.unicodeScalars.contains { scalar in
            switch scalar.value {
            case 0x1100...0x11FF, // Hangul Jamo
                 0x2E80...0x2FDF, // CJK Radicals Supplement & Kangxi Radicals
                 0x3005...0x3007, // Ideographic iteration and zero marks
                 0x3040...0x30FF, // Hiragana & Katakana
                 0x3100...0x31BF, // Bopomofo, Hangul Compatibility Jamo, Kanbun
                 0x31F0...0x31FF, // Katakana Phonetic Extensions
                 0x3400...0x4DBF, // CJK Unified Ideographs Extension A
                 0x4E00...0x9FFF, // CJK Unified Ideographs
                 0xA960...0xA97F, // Hangul Jamo Extended-A
                 0xAC00...0xD7AF, // Hangul Syllables
                 0xD7B0...0xD7FF, // Hangul Jamo Extended-B
                 0xF900...0xFAFF, // CJK Compatibility Ideographs
                 0xFF65...0xFFDC, // Halfwidth Katakana & Hangul
                 0x20000...0x2FA1F, // CJK Unified Ideographs Extensions B–F & Compatibility Supplement
                 0x30000...0x323AF: // CJK Unified Ideographs Extensions G–I
                return true
            default:
                return false
            }
        }
    }
}
