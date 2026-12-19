import Foundation

/// Bytecode instruction for the linear-time Thompson NFA / PikeVM regex engine.
enum LinearRegexInstruction: Equatable, Sendable {
    case char(Character, lowercased: String, caseInsensitive: Bool)
    case any(dotMatchesNewline: Bool)
    case charClass(LinearRegexCharClass, caseInsensitive: Bool)
    case assert(LinearRegexAssertion)
    case split(Int, Int)
    case jump(Int)
    case save(Int)
    case match
}

enum LinearRegexAssertion: Equatable, Sendable {
    case startOfInput
    case endOfInput
    case startOfLine
    case endOfLine
    case wordBoundary
    case nonWordBoundary
}

struct LinearRegexCharClass: Equatable, Sendable {
    enum Item: Equatable, Sendable {
        case single(Character, lowercased: String)
        case range(UInt32, UInt32)
        case digit
        case nonDigit
        case word
        case nonWord
        case whitespace
        case nonWhitespace
    }

    let negated: Bool
    let items: [Item]

    func matches(_ character: Character, caseInsensitive: Bool) -> Bool {
        var matched = false
        for item in items {
            if itemMatches(item, character: character, caseInsensitive: caseInsensitive) {
                matched = true
                break
            }
        }
        return negated ? !matched : matched
    }

    private func itemMatches(
        _ item: Item,
        character: Character,
        caseInsensitive: Bool
    ) -> Bool {
        switch item {
        case .single(let expected, let expectedLower):
            if character == expected { return true }
            if caseInsensitive {
                return String(character).lowercased() == expectedLower
            }
            return false
        case .range(let low, let high):
            if let scalar = character.unicodeScalars.first?.value,
               character.unicodeScalars.count == 1,
               scalar >= low && scalar <= high {
                return true
            }
            if caseInsensitive {
                for variant in [String(character).lowercased(), String(character).uppercased()] {
                    if variant.unicodeScalars.count == 1,
                       let foldedScalar = variant.unicodeScalars.first?.value,
                       foldedScalar >= low && foldedScalar <= high {
                        return true
                    }
                }
            }
            return false
        case .digit:
            return character.isWholeNumber
        case .nonDigit:
            return !character.isWholeNumber
        case .word:
            return AbbreviationMatcher.isWordCharacter(character)
        case .nonWord:
            return !AbbreviationMatcher.isWordCharacter(character)
        case .whitespace:
            return DelimiterSet.isWhitespaceDelimiter(character)
        case .nonWhitespace:
            return !DelimiterSet.isWhitespaceDelimiter(character)
        }
    }
}

/// Compiled bytecode program and capture metadata produced by `LinearRegexParser`.
struct LinearRegexProgram: Equatable, Sendable {
    let instructions: [LinearRegexInstruction]
    let captureGroupCount: Int
    let captureGroupNames: [String]
    let namedCaptureIndices: [String: Int]
}

/// Recursive-descent parser and bytecode compiler for the linear-time NFA regex engine.
///
/// Enforces bounded pattern length, quantifier expansion, and instruction count so that both
/// compile time and $O(n \cdot m)$ match time remain strictly bounded on `CGEventTap`.
struct LinearRegexParser {
    static let maxPatternLength = 512
    static let maxInstructions = 4_096
    static let maxQuantifierRepeat = 128

    private struct Flags {
        var caseInsensitive: Bool
        var dotMatchesNewline: Bool
        var multiline: Bool
    }

    private indirect enum Node {
        case empty
        case char(Character, caseInsensitive: Bool)
        case any(dotMatchesNewline: Bool)
        case charClass(LinearRegexCharClass, caseInsensitive: Bool)
        case assert(LinearRegexAssertion)
        case sequence([Node])
        case alternation([Node])
        case repeatNode(Node, min: Int, max: Int?, greedy: Bool)
        case capture(index: Int, child: Node)
    }

    private let chars: [Character]
    private var cursor: Int = 0
    private var flags: Flags
    private var nextCaptureIndex: Int = 1
    private var captureNames: [String] = []
    private var namedCaptureIndices: [String: Int] = [:]

    private init(pattern: String, caseInsensitive: Bool) {
        self.chars = Array(pattern)
        self.flags = Flags(
            caseInsensitive: caseInsensitive,
            dotMatchesNewline: false,
            multiline: false
        )
    }

    static func compile(
        pattern: String,
        caseInsensitive: Bool
    ) throws -> LinearRegexProgram {
        guard !pattern.isEmpty else {
            throw LinearRegexError.emptyPattern
        }
        guard pattern.count <= maxPatternLength else {
            throw LinearRegexError.patternTooLong(limit: maxPatternLength)
        }

        var parser = LinearRegexParser(pattern: pattern, caseInsensitive: caseInsensitive)
        let ast = try parser.parseAlternation(stopAtCloseParen: false)
        if parser.cursor < parser.chars.count {
            if parser.chars[parser.cursor] == ")" {
                throw LinearRegexError.unmatchedClosingParen
            }
            throw LinearRegexError.unclosedGroup
        }

        var instructions: [LinearRegexInstruction] = []
        instructions.reserveCapacity(min(256, pattern.count * 2 + 4))
        try parser.emit(.save(0), into: &instructions)
        try parser.compileNode(ast, into: &instructions)
        try parser.emit(.save(1), into: &instructions)
        try parser.emit(.match, into: &instructions)

        return LinearRegexProgram(
            instructions: instructions,
            captureGroupCount: parser.nextCaptureIndex - 1,
            captureGroupNames: parser.captureNames,
            namedCaptureIndices: parser.namedCaptureIndices
        )
    }

    // MARK: - Recursive-descent parser

    private mutating func parseAlternation(stopAtCloseParen: Bool) throws -> Node {
        var branches: [Node] = []
        let savedFlags = flags
        branches.append(try parseSequence(stopAtCloseParen: stopAtCloseParen))
        while cursor < chars.count && chars[cursor] == "|" {
            cursor += 1
            flags = savedFlags
            branches.append(try parseSequence(stopAtCloseParen: stopAtCloseParen))
        }
        if branches.count == 1 {
            return branches[0]
        }
        return .alternation(branches)
    }

    private mutating func parseSequence(stopAtCloseParen: Bool) throws -> Node {
        var items: [Node] = []
        while cursor < chars.count {
            let ch = chars[cursor]
            if ch == "|" {
                break
            }
            if ch == ")" {
                if stopAtCloseParen {
                    break
                }
                throw LinearRegexError.unmatchedClosingParen
            }
            if ch == "*" || ch == "+" || ch == "?" {
                throw LinearRegexError.danglingQuantifier(ch)
            }
            let atom = try parseAtom()
            let quantified = try parseOptionalQuantifier(for: atom)
            if case .empty = quantified {
                continue
            }
            items.append(quantified)
        }
        if items.isEmpty {
            return .empty
        }
        if items.count == 1 {
            return items[0]
        }
        return .sequence(items)
    }

    private mutating func parseAtom() throws -> Node {
        let ch = chars[cursor]
        switch ch {
        case "(":
            return try parseGroup()
        case "[":
            let charClass = try parseCharacterClass()
            return .charClass(charClass, caseInsensitive: flags.caseInsensitive)
        case ".":
            cursor += 1
            return .any(dotMatchesNewline: flags.dotMatchesNewline)
        case "^":
            cursor += 1
            return .assert(flags.multiline ? .startOfLine : .startOfInput)
        case "$":
            cursor += 1
            return .assert(flags.multiline ? .endOfLine : .endOfInput)
        case "\\":
            return try parseEscapeAtom()
        default:
            cursor += 1
            return .char(ch, caseInsensitive: flags.caseInsensitive)
        }
    }

    private mutating func parseGroup() throws -> Node {
        cursor += 1 // consume '('
        guard cursor < chars.count else {
            throw LinearRegexError.unclosedGroup
        }

        if chars[cursor] == "?" {
            cursor += 1 // consume '?'
            guard cursor < chars.count else {
                throw LinearRegexError.unclosedGroup
            }
            let next = chars[cursor]
            switch next {
            case "=":
                throw LinearRegexError.unsupportedLookaround(token: "(?=...)")
            case "!":
                throw LinearRegexError.unsupportedLookaround(token: "(?!...)")
            case ">":
                throw LinearRegexError.unsupportedFeature(token: "(?>...)")
            case "<":
                if cursor + 1 < chars.count {
                    let after = chars[cursor + 1]
                    if after == "=" {
                        throw LinearRegexError.unsupportedLookaround(token: "(?<=...)")
                    }
                    if after == "!" {
                        throw LinearRegexError.unsupportedLookaround(token: "(?<!...)")
                    }
                }
                cursor += 1 // consume '<'
                return try parseNamedCaptureBody()
            case "P":
                cursor += 1 // consume 'P'
                guard cursor < chars.count else {
                    throw LinearRegexError.unclosedGroup
                }
                if chars[cursor] == "<" {
                    cursor += 1 // consume '<'
                    return try parseNamedCaptureBody()
                }
                if chars[cursor] == "=" {
                    var name = ""
                    cursor += 1
                    while cursor < chars.count && chars[cursor] != ")" {
                        name.append(chars[cursor])
                        cursor += 1
                    }
                    throw LinearRegexError.unsupportedBackreference(token: "(?P=\(name))")
                }
                throw LinearRegexError.invalidGroupName(String(chars[cursor]))
            case ":":
                cursor += 1 // consume ':'
                let savedFlags = flags
                let body = try parseAlternation(stopAtCloseParen: true)
                guard cursor < chars.count && chars[cursor] == ")" else {
                    throw LinearRegexError.unclosedGroup
                }
                cursor += 1
                flags = savedFlags
                return body
            default:
                return try parseInlineFlagsGroup()
            }
        }

        let groupIndex = nextCaptureIndex
        nextCaptureIndex += 1
        let savedFlags = flags
        let body = try parseAlternation(stopAtCloseParen: true)
        guard cursor < chars.count && chars[cursor] == ")" else {
            throw LinearRegexError.unclosedGroup
        }
        cursor += 1
        flags = savedFlags
        return .capture(index: groupIndex, child: body)
    }

    private mutating func parseNamedCaptureBody() throws -> Node {
        var name = ""
        while cursor < chars.count && chars[cursor] != ">" {
            name.append(chars[cursor])
            cursor += 1
        }
        guard cursor < chars.count && chars[cursor] == ">" else {
            throw LinearRegexError.unclosedGroup
        }
        cursor += 1 // consume '>'
        guard Self.isValidGroupName(name) else {
            throw LinearRegexError.invalidGroupName(name)
        }
        guard namedCaptureIndices[name] == nil else {
            throw LinearRegexError.duplicateGroupName(name)
        }
        let groupIndex = nextCaptureIndex
        nextCaptureIndex += 1
        captureNames.append(name)
        namedCaptureIndices[name] = groupIndex

        let savedFlags = flags
        let body = try parseAlternation(stopAtCloseParen: true)
        guard cursor < chars.count && chars[cursor] == ")" else {
            throw LinearRegexError.unclosedGroup
        }
        cursor += 1
        flags = savedFlags
        return .capture(index: groupIndex, child: body)
    }

    private mutating func parseInlineFlagsGroup() throws -> Node {
        let savedFlags = flags
        var updatedFlags = flags
        var enabling = true
        var sawFlag = false

        while cursor < chars.count {
            let ch = chars[cursor]
            if ch == ")" {
                guard sawFlag else {
                    throw LinearRegexError.invalidInlineFlag("?")
                }
                cursor += 1
                flags = updatedFlags
                return .empty
            }
            if ch == ":" {
                guard sawFlag else {
                    throw LinearRegexError.invalidInlineFlag("?")
                }
                cursor += 1
                flags = updatedFlags
                let body = try parseAlternation(stopAtCloseParen: true)
                guard cursor < chars.count && chars[cursor] == ")" else {
                    throw LinearRegexError.unclosedGroup
                }
                cursor += 1
                flags = savedFlags
                return body
            }
            if ch == "-" {
                enabling = false
                cursor += 1
                continue
            }
            switch ch {
            case "i":
                updatedFlags.caseInsensitive = enabling
                sawFlag = true
            case "s":
                updatedFlags.dotMatchesNewline = enabling
                sawFlag = true
            case "m":
                updatedFlags.multiline = enabling
                sawFlag = true
            default:
                throw LinearRegexError.invalidInlineFlag(String(ch))
            }
            cursor += 1
        }
        throw LinearRegexError.unclosedGroup
    }

    private mutating func parseEscapeAtom() throws -> Node {
        cursor += 1 // consume '\'
        guard cursor < chars.count else {
            throw LinearRegexError.invalidEscape("\\")
        }
        let ch = chars[cursor]
        switch ch {
        case "1", "2", "3", "4", "5", "6", "7", "8", "9":
            throw LinearRegexError.unsupportedBackreference(token: "\\\(ch)")
        case "k":
            var token = "\\k"
            var scan = cursor + 1
            if scan < chars.count && chars[scan] == "<" {
                while scan < chars.count {
                    token.append(chars[scan])
                    if chars[scan] == ">" { break }
                    scan += 1
                }
            }
            throw LinearRegexError.unsupportedBackreference(token: token)
        case "d":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.digit]), caseInsensitive: false)
        case "D":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.nonDigit]), caseInsensitive: false)
        case "w":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.word]), caseInsensitive: false)
        case "W":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.nonWord]), caseInsensitive: false)
        case "s":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.whitespace]), caseInsensitive: false)
        case "S":
            cursor += 1
            return .charClass(LinearRegexCharClass(negated: false, items: [.nonWhitespace]), caseInsensitive: false)
        case "b":
            cursor += 1
            return .assert(.wordBoundary)
        case "B":
            cursor += 1
            return .assert(.nonWordBoundary)
        case "A":
            cursor += 1
            return .assert(.startOfInput)
        case "z":
            cursor += 1
            return .assert(.endOfInput)
        default:
            let escaped = try parseEscapedCharacter()
            return .char(escaped, caseInsensitive: flags.caseInsensitive)
        }
    }

    private mutating func parseEscapedCharacter() throws -> Character {
        guard cursor < chars.count else {
            throw LinearRegexError.invalidEscape("\\")
        }
        let ch = chars[cursor]
        cursor += 1
        switch ch {
        case "n": return "\n"
        case "r": return "\r"
        case "t": return "\t"
        case "f": return "\u{000C}"
        case "v": return "\u{000B}"
        case "0": return "\u{0000}"
        case "x":
            return try parseHexScalar(fixedLength: 2)
        case "u":
            if cursor < chars.count && chars[cursor] == "{" {
                cursor += 1
                var hex = ""
                while cursor < chars.count && chars[cursor] != "}" {
                    hex.append(chars[cursor])
                    cursor += 1
                }
                guard cursor < chars.count && chars[cursor] == "}",
                      !hex.isEmpty, hex.count <= 8,
                      let value = UInt32(hex, radix: 16),
                      let scalar = Unicode.Scalar(value) else {
                    throw LinearRegexError.invalidEscape("\\u{\(hex)}")
                }
                cursor += 1
                return Character(scalar)
            }
            return try parseHexScalar(fixedLength: 4)
        default:
            return ch
        }
    }

    private mutating func parseHexScalar(fixedLength: Int) throws -> Character {
        guard cursor + fixedLength <= chars.count else {
            throw LinearRegexError.invalidEscape("\\x")
        }
        let hex = String(chars[cursor..<(cursor + fixedLength)])
        guard let value = UInt32(hex, radix: 16), let scalar = Unicode.Scalar(value) else {
            throw LinearRegexError.invalidEscape("\\\(hex)")
        }
        cursor += fixedLength
        return Character(scalar)
    }

    private mutating func parseCharacterClass() throws -> LinearRegexCharClass {
        cursor += 1 // consume '['
        guard cursor < chars.count else {
            throw LinearRegexError.unclosedCharacterClass
        }
        var negated = false
        if chars[cursor] == "^" {
            negated = true
            cursor += 1
        }
        var items: [LinearRegexCharClass.Item] = []
        var first = true

        while cursor < chars.count {
            if chars[cursor] == "]" && !first {
                cursor += 1
                return LinearRegexCharClass(negated: negated, items: items)
            }
            first = false

            let startItem = try parseClassItem()
            if cursor + 1 < chars.count && chars[cursor] == "-" && chars[cursor + 1] != "]" {
                guard case .single(let startChar, _) = startItem,
                      startChar.unicodeScalars.count == 1,
                      let startScalar = startChar.unicodeScalars.first?.value else {
                    throw LinearRegexError.invalidCharacterRange
                }
                cursor += 1 // consume '-'
                let endItem = try parseClassItem()
                guard case .single(let endChar, _) = endItem,
                      endChar.unicodeScalars.count == 1,
                      let endScalar = endChar.unicodeScalars.first?.value,
                      startScalar <= endScalar else {
                    throw LinearRegexError.invalidCharacterRange
                }
                items.append(.range(startScalar, endScalar))
            } else {
                items.append(startItem)
            }
        }
        throw LinearRegexError.unclosedCharacterClass
    }

    private mutating func parseClassItem() throws -> LinearRegexCharClass.Item {
        let ch = chars[cursor]
        if ch == "\\" {
            cursor += 1
            guard cursor < chars.count else {
                throw LinearRegexError.invalidEscape("\\")
            }
            switch chars[cursor] {
            case "d": cursor += 1; return .digit
            case "D": cursor += 1; return .nonDigit
            case "w": cursor += 1; return .word
            case "W": cursor += 1; return .nonWord
            case "s": cursor += 1; return .whitespace
            case "S": cursor += 1; return .nonWhitespace
            default:
                let escaped = try parseEscapedCharacter()
                return .single(escaped, lowercased: String(escaped).lowercased())
            }
        }
        cursor += 1
        return .single(ch, lowercased: String(ch).lowercased())
    }

    private mutating func parseOptionalQuantifier(for atom: Node) throws -> Node {
        guard cursor < chars.count else { return atom }
        let ch = chars[cursor]
        var minCount: Int
        var maxCount: Int?
        let token: String

        switch ch {
        case "*":
            cursor += 1
            minCount = 0
            maxCount = nil
            token = "*"
        case "+":
            cursor += 1
            minCount = 1
            maxCount = nil
            token = "+"
        case "?":
            cursor += 1
            minCount = 0
            maxCount = 1
            token = "?"
        case "{":
            guard let parsed = try parseBracedQuantifier() else {
                return atom
            }
            minCount = parsed.min
            maxCount = parsed.max
            token = "{m,n}"
        default:
            return atom
        }

        if case .empty = atom {
            throw LinearRegexError.danglingQuantifier(ch)
        }
        if case .assert = atom {
            throw LinearRegexError.danglingQuantifier(ch)
        }

        var greedy = true
        if cursor < chars.count {
            if chars[cursor] == "?" {
                greedy = false
                cursor += 1
            } else if chars[cursor] == "+" {
                throw LinearRegexError.unsupportedFeature(token: "\(token)+")
            }
        }
        return .repeatNode(atom, min: minCount, max: maxCount, greedy: greedy)
    }

    private mutating func parseBracedQuantifier() throws -> (min: Int, max: Int?)? {
        let saved = cursor
        cursor += 1 // consume '{'
        var minDigits = ""
        while cursor < chars.count && chars[cursor].isASCII && chars[cursor].isWholeNumber {
            minDigits.append(chars[cursor])
            cursor += 1
        }
        guard !minDigits.isEmpty else {
            // Treat `{foo}` as literal `{` when not starting with digits.
            cursor = saved
            return nil
        }
        guard let minVal = Int(minDigits), minVal <= Self.maxQuantifierRepeat else {
            throw LinearRegexError.invalidQuantifier
        }
        if cursor < chars.count && chars[cursor] == "}" {
            cursor += 1
            return (min: minVal, max: minVal)
        }
        guard cursor < chars.count && chars[cursor] == "," else {
            throw LinearRegexError.invalidQuantifier
        }
        cursor += 1 // consume ','
        if cursor < chars.count && chars[cursor] == "}" {
            cursor += 1
            return (min: minVal, max: nil)
        }
        var maxDigits = ""
        while cursor < chars.count && chars[cursor].isASCII && chars[cursor].isWholeNumber {
            maxDigits.append(chars[cursor])
            cursor += 1
        }
        guard cursor < chars.count && chars[cursor] == "}",
              let maxVal = Int(maxDigits),
              maxVal >= minVal,
              maxVal <= Self.maxQuantifierRepeat else {
            throw LinearRegexError.invalidQuantifier
        }
        cursor += 1 // consume '}'
        return (min: minVal, max: maxVal)
    }

    // MARK: - Bytecode compiler

    private func emit(
        _ instruction: LinearRegexInstruction,
        into instructions: inout [LinearRegexInstruction]
    ) throws {
        guard instructions.count < Self.maxInstructions else {
            throw LinearRegexError.complexityLimitExceeded(limit: Self.maxInstructions)
        }
        instructions.append(instruction)
    }

    private func compileNode(
        _ node: Node,
        into instructions: inout [LinearRegexInstruction]
    ) throws {
        switch node {
        case .empty:
            return
        case .char(let ch, let caseInsensitive):
            try emit(
                .char(ch, lowercased: String(ch).lowercased(), caseInsensitive: caseInsensitive),
                into: &instructions
            )
        case .any(let dotMatchesNewline):
            try emit(.any(dotMatchesNewline: dotMatchesNewline), into: &instructions)
        case .charClass(let charClass, let caseInsensitive):
            try emit(.charClass(charClass, caseInsensitive: caseInsensitive), into: &instructions)
        case .assert(let assertion):
            try emit(.assert(assertion), into: &instructions)
        case .sequence(let children):
            for child in children {
                try compileNode(child, into: &instructions)
            }
        case .capture(let index, let child):
            try emit(.save(index * 2), into: &instructions)
            try compileNode(child, into: &instructions)
            try emit(.save(index * 2 + 1), into: &instructions)
        case .alternation(let branches):
            try compileAlternation(branches, into: &instructions)
        case .repeatNode(let child, let minCount, let maxCount, let greedy):
            try compileRepeat(
                child: child,
                minCount: minCount,
                maxCount: maxCount,
                greedy: greedy,
                into: &instructions
            )
        }
    }

    private func compileAlternation(
        _ branches: [Node],
        into instructions: inout [LinearRegexInstruction]
    ) throws {
        guard !branches.isEmpty else { return }
        if branches.count == 1 {
            try compileNode(branches[0], into: &instructions)
            return
        }
        var jumpPatches: [Int] = []
        for index in 0..<(branches.count - 1) {
            let splitIndex = instructions.count
            try emit(.split(0, 0), into: &instructions)
            let branchStart = instructions.count
            try compileNode(branches[index], into: &instructions)
            let jumpIndex = instructions.count
            try emit(.jump(0), into: &instructions)
            jumpPatches.append(jumpIndex)
            let nextStart = instructions.count
            instructions[splitIndex] = .split(branchStart, nextStart)
        }
        try compileNode(branches[branches.count - 1], into: &instructions)
        let endIndex = instructions.count
        for jumpIndex in jumpPatches {
            instructions[jumpIndex] = .jump(endIndex)
        }
    }

    private func compileRepeat(
        child: Node,
        minCount: Int,
        maxCount: Int?,
        greedy: Bool,
        into instructions: inout [LinearRegexInstruction]
    ) throws {
        // Emit mandatory `minCount` copies.
        for _ in 0..<minCount {
            try compileNode(child, into: &instructions)
        }

        if let maxCount {
            // Bounded `{min,max}`: emit `max - min` optional copies.
            for _ in minCount..<maxCount {
                let splitIndex = instructions.count
                try emit(.split(0, 0), into: &instructions)
                let bodyStart = instructions.count
                try compileNode(child, into: &instructions)
                let afterBody = instructions.count
                instructions[splitIndex] = greedy
                    ? .split(bodyStart, afterBody)
                    : .split(afterBody, bodyStart)
            }
        } else {
            // Unbounded `*` tail after `minCount` required copies.
            let splitIndex = instructions.count
            try emit(.split(0, 0), into: &instructions)
            let bodyStart = instructions.count
            try compileNode(child, into: &instructions)
            try emit(.jump(splitIndex), into: &instructions)
            let afterLoop = instructions.count
            instructions[splitIndex] = greedy
                ? .split(bodyStart, afterLoop)
                : .split(afterLoop, bodyStart)
        }
    }

    private static func isValidGroupName(_ name: String) -> Bool {
        guard let first = name.first else { return false }
        let isValidStart = first.isASCII && (first.isLetter || first == "_")
        guard isValidStart else { return false }
        return name.allSatisfy { ch in
            ch.isASCII && (ch.isLetter || ch.isWholeNumber || ch == "_")
        }
    }
}
